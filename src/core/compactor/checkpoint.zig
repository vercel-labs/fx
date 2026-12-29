//! The saved form of a context compaction checkpoint.
//!
//! A checkpoint's `summary` string holds `marker` followed by the JSON of a
//! `Payload`: every turn since the last fold with its user messages and final
//! reply exact, a summary of what the assistant did in between and a line for
//! each tool call; the session's rules, facts, decisions and status as
//! entries that are only ever added; the skills and MCP tools it used; one
//! summary standing in for the earlier compactions saved whole as L1 through
//! L<ledger_count>; and how many turns and tool calls are saved word for word
//! (M1 through M<turn_count>, T1 through T<tool_count>). Every session codec
//! keeps treating the string as opaque text. Checkpoints written before this format
//! hold model-visible text directly and keep working.
//!
//! This file is the one place that tells the formats apart and renders what
//! the model reads.

const std = @import("std");
const trace = @import("trace.zig");
const records = @import("records.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const json_decode = @import("../shared/json_decode.zig");
const types = @import("../shared/types.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const text_utils = @import("../shared/text_utils.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");

const Allocator = std.mem.Allocator;

pub const marker = "fx-compactor-v1\n";
/// How checkpoints written by the previous compactor begin.
const legacy_handoff_open = "<context_handoff>";

/// One tool call as the compacted conversation lists it.
pub const Tool = struct {
    /// Saved whole as T<number>.
    number: usize,
    /// What code knows of the call: the tool, what it was given and how it
    /// ended.
    line: []const u8,
    /// Why it was used and what it showed, from the model; may be empty.
    why: []const u8 = "",
};

/// One compacted turn: its user messages and final reply word for word, what
/// the assistant did in between, and a line for each tool call. Once written
/// it never changes.
pub const Turn = struct {
    /// Saved word for word as M<number>. Zero only for user messages carried
    /// over from an older checkpoint format, which have no saved turn.
    number: usize = 0,
    /// The message that started the turn, then any the user added while it
    /// ran, exact.
    users: []const []const u8 = &.{},
    /// What the assistant did before its final reply, summarized.
    work: []const u8 = "",
    /// The assistant's final reply, exact. Empty when the turn ended without
    /// one.
    final: []const u8 = "",
    /// The turn's tool calls are T<first_tool> through T<last_tool>; zero when
    /// it made none.
    first_tool: usize = 0,
    last_tool: usize = 0,
    /// A line for each tool call. Empty in payloads written before them.
    tools: []const Tool = &.{},
};

/// The text a turn in progress keeps in a new payload, where its part
/// records hold its text so far. An fx that knows only the text, such as one
/// that forked the session, saves the turn with this in place of its earlier
/// part, so the record says what it lacks and where the rest is.
pub const open_turn_marker = "[This saved turn is partial: its earlier part is in part records that this fx could not read. The session log holds the whole turn, and each of its tool calls is saved as its own T record.]\n\n";

/// The turn that was still running when it was compacted. Its first user
/// message stays in the conversation right after the checkpoint.
pub const OpenTurn = struct {
    /// Messages the user added while it ran, exact.
    users: []const []const u8 = &.{},
    /// What the assistant has done so far, summarized.
    work: []const u8 = "",
    /// Its exact text so far, in payloads fx wrote before part records held
    /// it. In new ones, `open_turn_marker` when `last_part` names a part, so
    /// an fx that reads only this field saves a turn that says it is
    /// partial, and empty when the session keeps no records.
    text: []const u8 = "",
    /// The newest part record P<n> that holds its text so far, each part
    /// naming the one before it; zero when `text` holds it.
    last_part: usize = 0,
    first_tool: usize = 0,
    last_tool: usize = 0,
    tools: []const Tool = &.{},
};

/// The letters of entry IDs, in the order their sections are shown: rules,
/// facts, decisions, status, open.
pub const entry_kinds = "RFDSO";

/// The IDs an entry says it replaces, like `S1` in `...; replaces S1`.
/// `arena` owns the list.
pub fn replacedIds(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, at, "replaces ")) |found| {
        at = found + "replaces ".len;
        var words = std.mem.tokenizeAny(u8, text[at..], " ,;");
        while (words.next()) |raw| {
            const word = std.mem.trimEnd(u8, raw, ".)]");
            if (std.mem.eql(u8, word, "and")) continue;
            if (!isEntryId(word)) break;
            try out.append(arena, word);
        }
    }
    return out.items;
}

/// Whether `word` is an entry ID, such as R3.
pub fn isEntryId(word: []const u8) bool {
    if (word.len < 2 or std.mem.findScalar(u8, entry_kinds, word[0]) == null) return false;
    for (word[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// One entry of the session's rules, facts, decisions or status. Entries are
/// only ever added; a newer one may say it replaces an older one.
pub const Entry = struct {
    /// Like `R3`. Its letter names its section.
    id: []const u8,
    /// The whole entry as written, starting with its ID.
    text: []const u8,
};

/// A skill, MCP server or MCP tool the work used, found in its tool calls.
pub const Used = struct {
    kind: Kind,
    /// A skill's location as the agent loaded it, an MCP tool's name like
    /// `mcp_linear_list_issues`, or with kind `mcp`, the name of an MCP
    /// server the work opened, like `linear`, which no MCP tool's name is.
    name: []const u8,
    calls: usize = 1,
    first_tool: usize = 0,
    last_tool: usize = 0,

    pub const Kind = enum { skill, mcp };
};

/// One image a saved user message carried: its turn number (zero while open) and its saved file.
pub const ImageRef = struct {
    turn: usize = 0,
    id: usize,
    path: ?[]const u8 = null,
};

pub const Payload = struct {
    /// The session's rules, facts, decisions and status, oldest first. After
    /// earlier compactions' ledgers are saved away, only their rules still in
    /// force stay here, and the status and open entries the next compaction
    /// wrote again.
    entries: []const Entry = &.{},
    /// Skills and MCP tools used, in the order first used.
    used: []const Used = &.{},
    /// One summary of everything before `turns`: of the ledgers saved as L1
    /// through L<ledger_count>, or in payloads written before the entries, of
    /// the earlier conversation.
    earlier: []const u8 = "",
    /// The compacted turns, oldest first.
    turns: []const Turn = &.{},
    open: ?OpenTurn = null,
    /// Turns and tool calls are numbered through these counts.
    turn_count: usize = 0,
    tool_count: usize = 0,
    /// Each compaction saves the one before it whole as L1, L2, and so on.
    ledger_count: usize = 0,
    /// The highest number of each kind of entry, in `entry_kinds` order,
    /// counting entries only a saved ledger still holds. New entries are
    /// numbered above them.
    highest: [entry_kinds.len]usize = @splat(0),
    /// False when the session is not saved, so no turn or tool call can be
    /// opened later.
    saved: bool = true,
    /// The provider's own compaction block, when the conversation's model
    /// wrote one: requests to that model send it in place of the compacted
    /// turns, and requests to any other model read the rest of this payload.
    provider: ?ProviderBlock = null,
    /// The runtime context the requests after fx's own summary are sent
    /// with, one system message text each, when the summary starts a new
    /// copy. Later requests send it unchanged, so nothing after the summary
    /// changes (D94). Empty when the copy is kept elsewhere: in `provider`'s
    /// block, or with the turn that captured it.
    runtime_context: []const []const u8 = &.{},
    /// Images saved user messages carried, oldest first; a ref with turn zero follows the open turn.
    images: []const ImageRef = &.{},
    /// How many image notes folded out of view before those in `images`; zero in older payloads.
    older_images: usize = 0,
    /// "dropped" when the raw turns kept after this checkpoint go without
    /// their reasoning, as another model's turns do, also after a resume
    /// (D125). Null when they keep it, and in checkpoints written before the
    /// field; an older fx ignores it and summarizes them again.
    kept_reasoning: ?[]const u8 = null,
    /// The toolbox menu the conversation sent before this compaction, which
    /// every later request sends unchanged (D103,
    /// `tests/tla/toolbox/Toolbox.tla` MenuFixed). Null in checkpoints written
    /// before it, and for a conversation that sent none; an older fx ignores
    /// it.
    toolbox_menu: ?ToolboxMenu = null,
};

/// `Payload.kept_reasoning` of a checkpoint whose kept turns go without
/// their reasoning.
pub const kept_reasoning_dropped = "dropped";

/// A conversation's toolbox menu as a checkpoint keeps it.
pub const ToolboxMenu = struct {
    /// The lead and the menu, as the requests send them.
    text: []const u8,
    /// `toolbox.entriesHash` of what the menu lists.
    entries_hash: u64,
};

/// The toolbox menu a checkpoint keeps, or null when it keeps none.
pub fn toolboxMenu(arena: Allocator, summary: []const u8) Allocator.Error!?ToolboxMenu {
    const payload = try parse(arena, summary) orelse return null;
    return payload.toolbox_menu;
}

/// A compaction block a provider wrote over the turns a checkpoint replaces
/// (`tests/tla/compaction/ProviderCompaction.tla` KeepCompaction and
/// WholeCompaction).
const ProviderBlock = struct {
    /// The provider authority that holds it, as `model_provider.ProviderId`
    /// names it.
    provider: []const u8,
    /// The model that wrote it; only that model reads it.
    model: []const u8,
    /// The reply's text: Anthropic's summary, or empty for OpenAI's sealed
    /// item.
    text: []const u8 = "",
    /// The reply's parts as its provider replay records them.
    parts_json: []const u8,
    /// How many whole turns the compaction kept right after the block. Their
    /// reasoning from any other model goes as text: that model reads fx's
    /// summary in place of the block, so the reasoning would follow a prefix
    /// it was never written after (ProviderCompaction.tla KeptAfterBlock).
    kept_turns: usize = 0,
    /// The runtime context the turns after the block were sent with, one
    /// system message text each. Later requests send it unchanged, so
    /// nothing before those turns changes (D94).
    runtime_context: []const []const u8 = &.{},
    /// The effort the compaction request named, for a model that takes
    /// effort changes as messages. Later requests name it too, so the block's
    /// reasoning stays valid (D106). An older block has none.
    reasoning_anchor: ?[]const u8 = null,

    /// Leaves out an absent anchor, so a block without one keeps the bytes an
    /// fx from before anchors wrote.
    pub fn jsonStringify(self: ProviderBlock, writer: anytype) !void {
        try writer.beginObject();
        inline for (.{ "provider", "model", "text", "parts_json", "kept_turns", "runtime_context" }) |name| {
            try writer.objectField(name);
            try writer.write(@field(self, name));
        }
        if (self.reasoning_anchor) |anchor| {
            try writer.objectField("reasoning_anchor");
            try writer.write(anchor);
        }
        try writer.endObject();
    }
};

/// How the note for an image a compacted user message carried begins
/// (`writeImageNote`). Folded image notes start with it.
const image_note_open = "[There was an image here (Image #";

/// Writes the note for image `id` that a compacted user message starts
/// with, ending at a line break: where the session saved the image, or
/// that it kept no file. The path is quoted as in the note each request
/// gives while the image is sent (`image_attachments.noteAttachmentLocations`):
/// a home folder can hold spaces or brackets.
pub fn writeImageNote(writer: *std.Io.Writer, id: usize, saved_path: ?[]const u8) std.Io.Writer.Error!void {
    try writer.print(image_note_open ++ "{d}), ", .{id});
    const path = saved_path orelse return writer.writeAll("not saved.]\n");
    try writer.writeAll("saved at ");
    try text_utils.writeJsonCompact(path, writer);
    try writer.writeAll("; read_file it to see it again.]\n");
}

/// The most image notes the summary of earlier compactions keeps in view.
/// Older ones stay word for word in their saved turns.
const max_image_notes = 20;

/// Heads the image notes at the end of the summary of earlier compactions.
const image_notes_heading = "Images in earlier turns:\n";
const older_image_notes = " older image notes are in the saved turns; read_tool_result finds them by searching \"There was an image here\".";

/// The image notes the summary of earlier compactions keeps, oldest first,
/// each naming its turn, and how many older ones left the view.
pub const ImageNotes = struct {
    lines: []const []const u8 = &.{},
    /// The refs that stay in the payload: the folded ones kept in view, then
    /// those of the turn in progress.
    images: []const ImageRef = &.{},
    older: usize = 0,
};

/// The image notes the summary keeps once `previous` folds: one line for
/// each of the newest `max_image_notes` refs whose turns folded away, and
/// the refs that stay. Refs of the turn in progress carry over without a
/// line. `arena` owns the result.
pub fn foldedImageNotes(arena: Allocator, previous: Payload) Allocator.Error!ImageNotes {
    var folded: std.ArrayList(ImageRef) = .empty;
    var open: std.ArrayList(ImageRef) = .empty;
    for (previous.images) |image| {
        const list = if (image.turn == 0) &open else &folded;
        try list.append(arena, image);
    }
    const left = folded.items.len -| max_image_notes;
    const kept = folded.items[left..];
    var lines: std.ArrayList([]const u8) = .empty;
    for (kept) |image| {
        var line: std.Io.Writer.Allocating = .init(arena);
        line.writer.print("M{d}: ", .{image.turn}) catch return error.OutOfMemory;
        writeImageNote(&line.writer, image.id, image.path) catch return error.OutOfMemory;
        const written = line.written();
        try lines.append(arena, written[0 .. written.len - 1]);
    }
    const images = try std.mem.concat(arena, ImageRef, &.{ kept, open.items });
    return .{ .lines = lines.items, .images = images, .older = previous.older_images +| left };
}

/// `summary` with `notes` at its end, in place of the notes it had.
/// Allocated with `arena` when it changes.
pub fn withImageNotes(arena: Allocator, summary: []const u8, notes: ImageNotes) Allocator.Error![]const u8 {
    const text = stripImageNotes(summary);
    if (notes.lines.len == 0 and notes.older == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, text);
    if (text.len > 0) try out.appendSlice(arena, "\n\n");
    try out.appendSlice(arena, image_notes_heading);
    for (notes.lines, 0..) |line, index| {
        if (index > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    if (notes.older > 0) try fmt_rt.appendPrint(&out, arena, "{s}{d}" ++ older_image_notes, .{ if (notes.lines.len > 0) "\n" else "", notes.older });
    return out.items;
}

/// `summary` without the image notes block at its end, if it has one.
fn stripImageNotes(summary: []const u8) []const u8 {
    if (std.mem.startsWith(u8, summary, image_notes_heading)) return "";
    const at = std.mem.find(u8, summary, "\n\n" ++ image_notes_heading) orelse return summary;
    return summary[0..at];
}

/// The provider block a checkpoint holds, or null for fx's own summary.
pub fn providerBlock(arena: Allocator, summary: []const u8) Allocator.Error!?ProviderBlock {
    const payload = try parse(arena, summary) orelse return null;
    return payload.provider;
}

/// The runtime context a checkpoint keeps for the requests after it: its
/// provider block's, or the one fx's own summary saved. Empty when it keeps
/// none, as in a checkpoint written before either field. `arena` owns the
/// result.
pub fn savedRuntimeContext(arena: Allocator, summary: []const u8) Allocator.Error![]const []const u8 {
    const payload = try parse(arena, summary) orelse return &.{};
    if (payload.provider) |block| return block.runtime_context;
    return payload.runtime_context;
}

/// The highest number of each kind of entry `payload` has used, in
/// `entry_kinds` order.
pub fn highestIds(payload: Payload) [entry_kinds.len]usize {
    var highest = payload.highest;
    for (payload.entries) |entry| {
        // A saved checkpoint is read back from disk, where an ID may be malformed.
        if (!isEntryId(entry.id)) continue;
        const kind = std.mem.findScalar(u8, entry_kinds, entry.id[0]).?;
        const number = std.fmt.parseUnsigned(usize, entry.id[1..], 10) catch continue;
        highest[kind] = @max(highest[kind], number);
    }
    return highest;
}

/// `id` names an entry numbered no higher than the highest of its kind, so
/// it was used, whether or not `entries` still holds it.
pub fn wasUsed(id: []const u8, highest: [entry_kinds.len]usize) bool {
    if (!isEntryId(id)) return false;
    const kind = std.mem.findScalar(u8, entry_kinds, id[0]).?;
    const number = std.fmt.parseUnsigned(usize, id[1..], 10) catch return false;
    return number > 0 and number <= highest[kind];
}

/// Returns the checkpoint string for `payload`. Caller owns it.
pub fn encode(alloc: Allocator, payload: Payload) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(marker) catch return error.OutOfMemory;
    std.json.Stringify.value(payload, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn isPayload(summary: []const u8) bool {
    return std.mem.startsWith(u8, summary, marker);
}

/// True when the checkpoint stands in for everything before it, so earlier
/// raw turns and older checkpoints are no longer part of the context.
pub fn replacesPriorContext(summary: []const u8) bool {
    return isPayload(summary) or std.mem.startsWith(u8, summary, legacy_handoff_open);
}

/// The index of the summary where the context of `history` starts: the
/// newest one that stands in for everything before it, or, when none does,
/// the oldest one, which a session saved before such checkpoints starts
/// with. Null without a summary. A later summary that does not stand in for
/// the turns before it, such as the note an open adds for the turns it left
/// out of a cycle that failed to compact, is read beside this one and never
/// takes its place.
pub fn contextStart(history: []const types.HistoryTurn) ?usize {
    var oldest: ?usize = null;
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const entry = switch (history[index]) {
            .compacted_summary => |entry| entry,
            .assistant, .interrupted => continue,
        };
        if (replacesPriorContext(entry.summary)) return index;
        oldest = index;
    }
    return oldest;
}

/// Checkpoints written by the previous compactor name a state file in the
/// session's tool-results store that holds the user messages word for word
/// and the summary, as `fx-compaction-state-v1 <handle> <bytes> <sha256>`.
const LegacyStateRef = struct {
    handle: []const u8,
    bytes: usize,
    sha256: [32]u8,
};

const legacy_state_tag = "fx-compaction-state-v1 ";

/// The state file named by an older checkpoint, if it names one.
pub fn legacyStateRef(summary: []const u8) ?LegacyStateRef {
    if (isPayload(summary)) return null;
    const start = (std.mem.find(u8, summary, legacy_state_tag) orelse return null) + legacy_state_tag.len;
    const line_end = std.mem.findScalarPos(u8, summary, start, '\n') orelse summary.len;
    var fields = std.mem.tokenizeScalar(u8, summary[start..line_end], ' ');
    const handle = fields.next() orelse return null;
    const bytes = std.fmt.parseUnsigned(usize, fields.next() orelse return null, 10) catch return null;
    const digest_hex = fields.next() orelse return null;
    if (digest_hex.len != 64) return null;
    var ref: LegacyStateRef = .{ .handle = handle, .bytes = bytes, .sha256 = undefined };
    _ = std.fmt.hexToBytes(&ref.sha256, digest_hex) catch return null;
    return ref;
}

/// Reads the previous compactor's state file. Its user messages become
/// unnumbered turns, since that compactor saved no turns or tool calls.
/// Returns null when the bytes do not match the checkpoint or do not parse.
/// `arena` owns the result.
pub fn parseLegacyState(arena: Allocator, ref: LegacyStateRef, bytes: []const u8) Allocator.Error!?Payload {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (bytes.len != ref.bytes or !std.mem.eql(u8, &digest, &ref.sha256)) {
        trace.log(true, "earlier state file does not match its checkpoint handle={s} bytes={d}", .{ ref.handle, bytes.len });
        return null;
    }
    const State = struct { summary: []const u8, users: []const []const u8 };
    // The older compactor wrote the summary and the user's words, both
    // UTF-8, as JSON strings.
    const state = json_decode.text_only.parseFromSliceLeaky(State, arena, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            trace.log(true, "earlier state file unreadable handle={s} err={s}", .{ ref.handle, @errorName(err) });
            return null;
        },
    };
    const turns = try arena.alloc(Turn, state.users.len);
    for (turns, 0..) |*turn, index| turn.* = .{ .users = state.users[index .. index + 1] };
    return .{ .earlier = state.summary, .turns = turns };
}

/// Parses a payload checkpoint. Returns null for older formats and for a
/// damaged payload, which is traced. `arena` owns everything returned.
pub fn parse(arena: Allocator, summary: []const u8) Allocator.Error!?Payload {
    if (!isPayload(summary)) return null;
    // `encode` writes every text as a JSON string: each is UTF-8, cut only at
    // a character boundary, so text saved as an array of numbers is not fx's.
    const payload = json_decode.text_only.parseFromSliceLeaky(Payload, arena, summary[marker.len..], .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unreadable(summary, @errorName(err)),
    };
    const counts = [_]usize{ payload.turn_count, payload.tool_count, payload.ledger_count };
    if (std.mem.max(usize, &counts) > records.max_number) return unreadable(summary, "CountOutOfRange");
    return payload;
}

fn unreadable(summary: []const u8, reason: []const u8) ?Payload {
    // Every prompt parses the checkpoint, so this stays out of the bounded
    // /trace ring.
    debug_trace.logf("context_compaction", "checkpoint payload unreadable bytes={d} err={s}; using its raw text", .{ summary.len, reason });
    return null;
}

/// What the model reads for a payload checkpoint. `toolbox_name` names fx's
/// toolbox tool, or is null where the session has none
/// (`compactor.Request.toolbox_name`). Caller owns it.
pub fn render(alloc: Allocator, payload: Payload, toolbox_name: ?[]const u8) Allocator.Error![]u8 {
    return renderWith(alloc, payload, true, toolbox_name);
}

/// What `render` writes for `payload` except the text of its turns
/// (`renderTurn`), which goes after a line break inside it. Caller owns it.
pub fn renderFrame(alloc: Allocator, payload: Payload, toolbox_name: ?[]const u8) Allocator.Error![]u8 {
    return renderWith(alloc, payload, false, toolbox_name);
}

fn renderWith(alloc: Allocator, payload: Payload, with_turns: bool, toolbox_name: ?[]const u8) Allocator.Error![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, "<compacted_conversation>\nThis is the earlier part of this conversation, compacted. The user's messages and the assistant's final replies shown here are exact. " ++
        "What the assistant did in between is summarized, and each tool call has a line saying what it was and what it showed.\n\n");
    if (payload.ledger_count > 0) {
        try text.appendSlice(alloc, "Earlier compactions are saved whole as ");
        try appendRange(alloc, &text, 'L', 1, payload.ledger_count);
        try text.appendSlice(alloc, ", with their exact messages, notes and entries; open one with read_tool_result when the work needs it.");
        if (payload.earlier.len > 0) try fmt_rt.appendPrint(&text, alloc, " In short:\n{s}", .{payload.earlier});
        try text.appendSlice(alloc, "\n\n");
    } else if (payload.earlier.len > 0) {
        try fmt_rt.appendPrint(&text, alloc, "Earlier summary:\n{s}\n\n", .{payload.earlier});
    }
    if (with_turns) for (payload.turns) |turn| try renderTurn(alloc, &text, turn);
    if (payload.open) |open| {
        try text.appendSlice(alloc, "Turn in progress, whose first user message follows this:\n");
        for (open.users) |user| try fmt_rt.appendPrint(&text, alloc, "User, added while the assistant worked:\n{s}\n\n", .{user});
        if (open.work.len > 0) try fmt_rt.appendPrint(&text, alloc, "Assistant, in between so far:\n{s}\n\n", .{open.work});
        try appendTools(alloc, &text, "Its tools so far", open.tools, open.first_tool, open.last_tool);
    }
    try appendEntries(alloc, &text, payload.entries);
    try appendUsed(alloc, &text, payload, toolbox_name);
    try appendCheckNote(alloc, &text, payload);
    try appendSavedLine(alloc, &text, payload);
    try text.appendSlice(alloc, "</compacted_conversation>\n");
    return text.toOwnedSlice(alloc);
}

/// Appends what `render` writes for `turn`, which ends at a line break.
pub fn renderTurn(alloc: Allocator, text: *std.ArrayList(u8), turn: Turn) Allocator.Error!void {
    if (turn.number > 0) try fmt_rt.appendPrint(text, alloc, "Turn {d}\n", .{turn.number});
    for (turn.users, 0..) |user, index| {
        // Another agent's message that opened the turn is never shown as
        // the user's, in payloads saved before this too (RULES H2).
        if (index == 0) if (agentOpener(user)) |kind| {
            try appendLabel(alloc, text, kind, turn.number);
            try fmt_rt.appendPrint(text, alloc, ", not the user's words:\n{s}\n\n", .{user});
            continue;
        };
        try appendLabel(alloc, text, "User", turn.number);
        if (index > 0) try text.appendSlice(alloc, ", added while the assistant worked");
        try fmt_rt.appendPrint(text, alloc, ":\n{s}\n\n", .{user});
    }
    if (turn.work.len > 0) {
        try appendLabel(alloc, text, "Assistant", turn.number);
        try fmt_rt.appendPrint(text, alloc, ", in between:\n{s}\n\n", .{turn.work});
    }
    try appendTools(alloc, text, "Tools", turn.tools, turn.first_tool, turn.last_tool);
    if (turn.final.len > 0) {
        try appendLabel(alloc, text, "Assistant", turn.number);
        try fmt_rt.appendPrint(text, alloc, ", final reply:\n{s}\n\n", .{turn.final});
    }
}

/// A line for each tool call, or only their range in payloads written
/// before the lines.
fn appendTools(alloc: Allocator, text: *std.ArrayList(u8), heading: []const u8, tools: []const Tool, first: usize, last: usize) Allocator.Error!void {
    if (tools.len > 0) {
        try fmt_rt.appendPrint(text, alloc, "{s}:\n", .{heading});
        for (tools) |tool| {
            try fmt_rt.appendPrint(text, alloc, "  T{d} {s}", .{ tool.number, tool.line });
            if (tool.why.len > 0) try fmt_rt.appendPrint(text, alloc, ": {s}", .{tool.why});
            try text.append(alloc, '\n');
        }
        try text.append(alloc, '\n');
    } else if (first > 0) {
        try fmt_rt.appendPrint(text, alloc, "{s}: ", .{heading});
        try appendRange(alloc, text, 'T', first, last);
        try text.appendSlice(alloc, "\n\n");
    }
}

/// The session's entries under their sections, each in the order added, an
/// entry a later one replaces marked so.
fn appendEntries(alloc: Allocator, text: *std.ArrayList(u8), entries: []const Entry) Allocator.Error!void {
    var scratch_state: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const replaced_by = try scratch.alloc(?[]const u8, entries.len);
    @memset(replaced_by, null);
    for (entries) |entry| for (try replacedIds(scratch, entry.text)) |id| {
        for (entries, replaced_by) |older, *slot| if (std.mem.eql(u8, older.id, id)) {
            slot.* = entry.id;
        };
    };
    const Section = struct { heading: []const u8, kinds: []const u8 };
    const sections = [_]Section{
        .{ .heading = "Rules of the session:", .kinds = "R" },
        .{ .heading = "Facts of the session:", .kinds = "F" },
        .{ .heading = "Decisions:", .kinds = "D" },
        .{ .heading = "Status and open:", .kinds = "SO" },
    };
    for (sections) |section| {
        var written: usize = 0;
        for (entries, replaced_by) |entry, replacer| {
            if (entry.id.len == 0 or std.mem.findScalar(u8, section.kinds, entry.id[0]) == null) continue;
            if (written == 0) try fmt_rt.appendPrint(text, alloc, "{s}\n", .{section.heading});
            try text.appendSlice(alloc, entry.text);
            if (replacer) |id| try fmt_rt.appendPrint(text, alloc, replaced_mark ++ "{s})", .{id});
            try text.append(alloc, '\n');
            written += 1;
        }
        if (written > 0) try text.append(alloc, '\n');
    }
}

/// What a note or entry that failed a check ends with.
pub const check_mark = " [check: ";

/// What follows an entry a later one replaces, before the later one's ID.
pub const replaced_mark = " (replaced by ";

/// Says what check marks mean, when the payload has one.
fn appendCheckNote(alloc: Allocator, text: *std.ArrayList(u8), payload: Payload) Allocator.Error!void {
    if (!hasCheckMark(payload)) return;
    try text.appendSlice(alloc, "A note or entry marked [check: ...] says something code could not confirm in the saved turns and tool calls; confirm it there before relying on it.\n");
}

fn hasCheckMark(payload: Payload) bool {
    for (payload.entries) |entry| if (isMarked(entry.text)) return true;
    for (payload.turns) |turn| if (isMarked(turn.work) or toolsMarked(turn.tools)) return true;
    if (payload.open) |open| return isMarked(open.work) or toolsMarked(open.tools);
    return false;
}

fn isMarked(text: []const u8) bool {
    return std.mem.find(u8, text, check_mark) != null;
}

fn toolsMarked(tools: []const Tool) bool {
    for (tools) |tool| if (isMarked(tool.why)) return true;
    return false;
}

/// What another agent's message that opened a turn is, like `Subagent
/// report`, read from the frame it travels in (`agent_frame`), or null when
/// `text` is not in one.
pub fn agentOpener(text: []const u8) ?[]const u8 {
    if (!agent_frame.isFrame(text)) return null;
    if (std.mem.startsWith(u8, text, agent_frame.message_header)) {
        const body = text[agent_frame.message_header.len..];
        const first_line = text[0 .. agent_frame.message_header.len + (std.mem.findScalar(u8, body, '\n') orelse body.len)];
        if (agent_frame.hasPeerSource(first_line)) return "Peer message";
    }
    const head = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    return head[0 .. std.mem.find(u8, head, " (") orelse head.len];
}

fn appendLabel(alloc: Allocator, text: *std.ArrayList(u8), who: []const u8, number: usize) Allocator.Error!void {
    try text.appendSlice(alloc, who);
    if (number > 0) try fmt_rt.appendPrint(text, alloc, " {d}", .{number});
}

/// `T3` or `T3–T9`.
fn appendRange(alloc: Allocator, text: *std.ArrayList(u8), prefix: u8, first: usize, last: usize) Allocator.Error!void {
    try fmt_rt.appendPrint(text, alloc, "{c}{d}", .{ prefix, first });
    if (last > first) try fmt_rt.appendPrint(text, alloc, "–{c}{d}", .{ prefix, last });
}

/// The skills and MCP tools the work used, each with its calls, and what
/// the model does to read one again: open it with toolbox, named
/// `toolbox_name`, where the session has it, or read its saved call back.
fn appendUsed(alloc: Allocator, text: *std.ArrayList(u8), payload: Payload, toolbox_name: ?[]const u8) Allocator.Error!void {
    const used = payload.used;
    if (used.len == 0) return;
    try text.appendSlice(alloc, "Skills and MCP tools used:\n");
    for (used) |entry| {
        const label = switch (entry.kind) {
            .skill => "skill",
            .mcp => if (types.isMcpToolName(entry.name)) "MCP tool" else "MCP server",
        };
        try fmt_rt.appendPrint(text, alloc, "- {s} {s}: ", .{ label, entry.name });
        if (entry.calls == 1) {
            try fmt_rt.appendPrint(text, alloc, "1 call, T{d}\n", .{entry.first_tool});
        } else {
            try fmt_rt.appendPrint(text, alloc, "{d} calls, first T{d}, last T{d}\n", .{ entry.calls, entry.first_tool, entry.last_tool });
        }
    }
    try text.appendSlice(alloc, "Skill text and tool schemas opened before this compaction are no longer in context.");
    const readable = payload.saved and payload.tool_count > 0;
    if (toolbox_name) |name| {
        try fmt_rt.appendPrint(text, alloc, " Open one again with {s} open before you rely on it", .{name});
        if (readable) try text.appendSlice(alloc, ", or read its call back by its T ID with read_tool_result");
        try text.appendSlice(alloc, ".");
    } else if (readable) {
        try text.appendSlice(alloc, " Read its call back by its T ID with read_tool_result before you rely on it.");
    }
    try text.appendSlice(alloc, "\n\n");
}

fn appendSavedLine(alloc: Allocator, text: *std.ArrayList(u8), payload: Payload) Allocator.Error!void {
    if (!payload.saved) return;
    const Part = struct { count: usize, one: []const u8, many: []const u8, letter: u8 };
    const parts = [_]Part{
        .{ .count = payload.turn_count, .one = "turn ", .many = "turns ", .letter = 'M' },
        .{ .count = payload.tool_count, .one = "tool call ", .many = "tool calls ", .letter = 'T' },
        .{ .count = payload.ledger_count, .one = "earlier compaction ", .many = "earlier compactions ", .letter = 'L' },
    };
    var shown: usize = 0;
    for (parts) |part| shown += @intFromBool(part.count > 0);
    if (shown == 0) return;
    try text.appendSlice(alloc, "Saved word for word: ");
    var index: usize = 0;
    for (parts) |part| if (part.count > 0) {
        if (index > 0) try text.appendSlice(alloc, if (index + 1 == shown) " and " else ", ");
        try text.appendSlice(alloc, if (part.count == 1) part.one else part.many);
        try appendRange(alloc, text, part.letter, 1, part.count);
        index += 1;
    };
    try text.appendSlice(alloc, ". Search them by text, or open one by its ID (like ");
    index = 0;
    for (parts) |part| if (part.count > 0) {
        if (index > 0) try text.appendSlice(alloc, if (index + 1 == shown) " or " else ", ");
        try fmt_rt.appendPrint(text, alloc, "{c}{d}", .{ part.letter, part.count });
        index += 1;
    };
    try text.appendSlice(alloc, "), with read_tool_result.\n");
}

/// The first way `payload` breaks the checkpoint's shape in what it keeps of
/// `earlier` and what it adds, or null. Code, not the model, writes the
/// shape, so a problem here is a bug and the checkpoint must not be saved:
/// - what `earlier` kept is unchanged, turn by turn and entry by entry, and
///   no saved ledger or entry number it counted goes missing;
/// - the new turns are numbered on from `earlier` through `turn_count`, each
///   with its user message;
/// - every new tool call has one line, in order within its turn, and they
///   run through `tool_count`;
/// - every entry has a well-formed ID of its own that starts its text.
pub fn shapeProblem(earlier: Payload, payload: Payload) ?[]const u8 {
    if (payload.turns.len < earlier.turns.len) return "an earlier turn is missing";
    for (earlier.turns, payload.turns[0..earlier.turns.len]) |before, after| {
        if (!sameTurn(before, after)) return "an earlier turn changed";
    }
    if (payload.ledger_count < earlier.ledger_count) return "a saved ledger is missing";
    for (payload.highest, earlier.highest) |after, before| if (after < before) return "the highest entry numbers went down";
    if (payload.entries.len < earlier.entries.len) return "an earlier entry is missing";
    for (earlier.entries, payload.entries[0..earlier.entries.len]) |before, after| {
        if (!std.mem.eql(u8, before.id, after.id) or !std.mem.eql(u8, before.text, after.text)) return "an earlier entry changed";
    }
    var next_turn = earlier.turn_count + 1;
    var previous_tool: usize = 0;
    var new_tools: usize = 0;
    for (payload.turns[earlier.turns.len..]) |turn| {
        if (turn.number != next_turn) return "the new turns are not numbered in order";
        next_turn += 1;
        if (turn.users.len == 0) return "a new turn has no user message";
        if (toolsProblem(turn.tools, turn.first_tool, turn.last_tool, payload.tool_count, &previous_tool)) |problem| return problem;
        new_tools += linesAbove(turn.tools, earlier.tool_count);
    }
    if (next_turn - 1 != payload.turn_count) return "the turn count does not match the turns";
    if (payload.open) |open| {
        if (toolsProblem(open.tools, open.first_tool, open.last_tool, payload.tool_count, &previous_tool)) |problem| return problem;
        new_tools += linesAbove(open.tools, earlier.tool_count);
    }
    if (earlier.tool_count + new_tools != payload.tool_count) return "a new tool call has no line";
    for (payload.entries, 0..) |entry, index| {
        if (!isEntryId(entry.id)) return "an entry has a malformed ID";
        if (!std.mem.startsWith(u8, entry.text, entry.id)) return "an entry does not start with its ID";
        for (payload.entries[0..index]) |other| if (std.mem.eql(u8, other.id, entry.id)) return "two entries share an ID";
    }
    return null;
}

fn sameTurn(a: Turn, b: Turn) bool {
    if (a.number != b.number or a.first_tool != b.first_tool or a.last_tool != b.last_tool) return false;
    if (!std.mem.eql(u8, a.work, b.work) or !std.mem.eql(u8, a.final, b.final)) return false;
    if (a.users.len != b.users.len or a.tools.len != b.tools.len) return false;
    for (a.users, b.users) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    for (a.tools, b.tools) |x, y| {
        if (x.number != y.number or !std.mem.eql(u8, x.line, y.line) or !std.mem.eql(u8, x.why, y.why)) return false;
    }
    return true;
}

/// Tool lines numbered within T<first> through T<last>, in order, each after
/// `previous.*`, which moves to the last of them.
fn toolsProblem(tools: []const Tool, first: usize, last: usize, count: usize, previous: *usize) ?[]const u8 {
    if (first > last or last > count) return "a turn's tool calls are out of range";
    for (tools) |tool| {
        if (tool.number < first or tool.number > last) return "a tool line is outside its turn";
        if (tool.number <= previous.*) return "the tool lines are out of order";
        if (tool.line.len == 0) return "a tool line is empty";
        previous.* = tool.number;
    }
    return null;
}

fn linesAbove(tools: []const Tool, number: usize) usize {
    var count: usize = 0;
    for (tools) |tool| count += @intFromBool(tool.number > number);
    return count;
}

/// Model-visible text for a payload checkpoint, or null for older formats.
/// A damaged payload yields its raw text so the session stays usable.
/// `toolbox_name` as `render` takes it.
pub fn modelText(alloc: Allocator, summary: []const u8, toolbox_name: ?[]const u8) Allocator.Error!?[]u8 {
    if (!isPayload(summary)) return null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const payload = try parse(arena_state.allocator(), summary) orelse
        return try alloc.dupe(u8, summary[marker.len..]);
    return try render(alloc, payload, toolbox_name);
}

const testing = std.testing;

const sample_payload: Payload = .{
    .earlier = "The assistant set up the repo and verified the build [M1].",
    .turns = &.{
        .{
            .number = 2,
            .users = &.{ "Fix the build.\nIt fails on main.", "also check the tests" },
            .work = "Found a missing semicolon (T4), fixed it, and ran the tests (T5).",
            .final = "Fixed. The build and all 12 tests pass.",
            .first_tool = 4,
            .last_tool = 5,
            .tools = &.{
                .{ .number = 4, .line = "shell zig build (failed, exit 1, 3 lines)", .why = "built to see the failure; a missing semicolon at src/a.zig:4" },
                .{ .number = 5, .line = "shell zig build test (exit 0, 12 lines)" },
            },
        },
        .{ .number = 3, .users = &.{"thanks"}, .final = "You're welcome." },
    },
    .entries = &.{
        .{ .id = "S1", .text = "S1: the build and tests pass (T5)" },
        .{ .id = "R1", .text = "R1 [M2]: \"also check the tests\"" },
        .{ .id = "F1", .text = "F1 (T4): src/a.zig:4 was missing a semicolon" },
        .{ .id = "O1", .text = "O1: nothing open" },
    },
    .turn_count = 3,
    .tool_count = 5,
};

test "payload checkpoints round trip and render each turn in order, then the entries" {
    const alloc = testing.allocator;
    const saved = try encode(alloc, sample_payload);
    defer alloc.free(saved);
    try testing.expect(isPayload(saved));
    try testing.expect(replacesPriorContext(saved));

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const back = (try parse(arena.allocator(), saved)).?;
    try testing.expectEqual(@as(usize, 2), back.turns.len);
    try testing.expectEqualStrings("also check the tests", back.turns[0].users[1]);
    try testing.expectEqualStrings("shell zig build test (exit 0, 12 lines)", back.turns[0].tools[1].line);
    try testing.expectEqualStrings("F1", back.entries[2].id);
    try testing.expectEqual(@as(usize, 5), back.tool_count);
    try testing.expect(back.open == null);

    const text = (try modelText(alloc, saved, null)).?;
    defer alloc.free(text);
    const expected =
        \\Earlier summary:
        \\The assistant set up the repo and verified the build [M1].
        \\
        \\Turn 2
        \\User 2:
        \\Fix the build.
        \\It fails on main.
        \\
        \\User 2, added while the assistant worked:
        \\also check the tests
        \\
        \\Assistant 2, in between:
        \\Found a missing semicolon (T4), fixed it, and ran the tests (T5).
        \\
        \\Tools:
        \\  T4 shell zig build (failed, exit 1, 3 lines): built to see the failure; a missing semicolon at src/a.zig:4
        \\  T5 shell zig build test (exit 0, 12 lines)
        \\
        \\Assistant 2, final reply:
        \\Fixed. The build and all 12 tests pass.
        \\
        \\Turn 3
        \\User 3:
        \\thanks
        \\
        \\Assistant 3, final reply:
        \\You're welcome.
        \\
        \\Rules of the session:
        \\R1 [M2]: "also check the tests"
        \\
        \\Facts of the session:
        \\F1 (T4): src/a.zig:4 was missing a semicolon
        \\
        \\Status and open:
        \\S1: the build and tests pass (T5)
        \\O1: nothing open
        \\
        \\Saved word for word: turns M1–M3 and tool calls T1–T5. Search them by text, or open one by its ID (like M3 or T5), with read_tool_result.
        \\</compacted_conversation>
        \\
    ;
    try testing.expect(std.mem.endsWith(u8, text, expected));
    try testing.expect(std.mem.startsWith(u8, text, "<compacted_conversation>\n"));
    try testing.expect(std.mem.find(u8, text, marker) == null);
    try testing.expect(std.mem.find(u8, text, "\"turn_count\"") == null);
}

test "a provider block keeps the request effort it was written at, and an older block reads without one (D106)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runtime_context = [_][]const u8{"ctx"};
    const block: ProviderBlock = .{ .provider = "gateway", .model = "openai/gpt-6.1-sol", .parts_json = "[]", .kept_turns = 2, .runtime_context = &runtime_context };
    // The bytes an fx from before the anchor wrote for this block, and still
    // writes for a block without one.
    const older = "{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"text\":\"\",\"parts_json\":\"[]\",\"kept_turns\":2,\"runtime_context\":[\"ctx\"]}";
    var plain: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(block, .{}, &plain.writer);
    try testing.expectEqualStrings(older, plain.written());

    var anchored_block = block;
    anchored_block.reasoning_anchor = "high";
    var anchored: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(anchored_block, .{}, &anchored.writer);
    try testing.expectEqualStrings(older[0 .. older.len - 1] ++ ",\"reasoning_anchor\":\"high\"}", anchored.written());

    const saved = try encode(arena, .{ .provider = anchored_block });
    try testing.expectEqualStrings("high", (try providerBlock(arena, saved)).?.reasoning_anchor.?);
    const older_saved = try encode(arena, .{ .provider = block });
    try testing.expect((try providerBlock(arena, older_saved)).?.reasoning_anchor == null);
    try testing.expectEqualStrings("ctx", (try providerBlock(arena, older_saved)).?.runtime_context[0]);
}

test "the turn in progress shows its summary, added messages and tools" {
    const alloc = testing.allocator;
    // Written before tool lines, so its tools show as a range.
    const text = try render(alloc, .{
        .turns = &.{},
        .open = .{ .users = &.{"use the staging db"}, .work = "Ran the migration dry run (T1).", .text = "exact text", .first_tool = 1, .last_tool = 1 },
        .tool_count = 1,
    }, null);
    defer alloc.free(text);
    try testing.expect(std.mem.find(u8, text, "Turn in progress, whose first user message follows this:\nUser, added while the assistant worked:\nuse the staging db\n") != null);
    try testing.expect(std.mem.find(u8, text, "Assistant, in between so far:\nRan the migration dry run (T1).\n") != null);
    try testing.expect(std.mem.find(u8, text, "Its tools so far: T1\n") != null);
    try testing.expect(std.mem.find(u8, text, "exact text") == null);
    try testing.expect(std.mem.find(u8, text, "Saved word for word: tool call T1. Search them by text, or open one by its ID (like T1)") != null);
}

test "an entry a later one replaces is shown replaced, and check marks are explained" {
    const alloc = testing.allocator;
    const marked = try render(alloc, .{ .entries = &.{
        .{ .id = "S1", .text = "S1 (T1): tests fail" },
        .{ .id = "D1", .text = "D1 (M1): cache the index" },
        .{ .id = "S2", .text = "S2 (T2): tests pass; replaces S1 and D1." },
        .{ .id = "F1", .text = "F1 (T2): 142 tests [check: not in the saved record: 142]" },
    }, .turn_count = 1, .tool_count = 2 }, null);
    defer alloc.free(marked);
    try testing.expect(std.mem.find(u8, marked, "S1 (T1): tests fail (replaced by S2)\n") != null);
    try testing.expect(std.mem.find(u8, marked, "D1 (M1): cache the index (replaced by S2)\n") != null);
    try testing.expect(std.mem.find(u8, marked, "S2 (T2): tests pass; replaces S1 and D1.\n") != null);
    try testing.expect(std.mem.find(u8, marked, "A note or entry marked [check: ...]") != null);

    const clean = try render(alloc, .{ .entries = &.{.{ .id = "F1", .text = "F1 (T2): 141 tests" }}, .turn_count = 1, .tool_count = 2 }, null);
    defer alloc.free(clean);
    try testing.expect(std.mem.find(u8, clean, "[check:") == null);
    try testing.expect(std.mem.find(u8, clean, "replaced by") == null);
}

test "the shape check passes what compaction builds and names what breaks it" {
    const first_tools = [_]Tool{.{ .number = 1, .line = "shell make (2 bytes)" }};
    const earlier: Payload = .{
        .turns = &.{.{ .number = 1, .users = &.{"build it"}, .final = "Built.", .first_tool = 1, .last_tool = 1, .tools = &first_tools }},
        .entries = &.{.{ .id = "F1", .text = "F1 (T1): make works" }},
        .turn_count = 1,
        .tool_count = 1,
    };
    const new_tools = [_]Tool{ .{ .number = 2, .line = "shell make test (3 lines)" }, .{ .number = 3, .line = "read_file a.zig (9 lines)" } };
    const good: Payload = .{
        .turns = &.{ earlier.turns[0], .{ .number = 2, .users = &.{"test it"}, .final = "Tested.", .first_tool = 2, .last_tool = 3, .tools = &new_tools } },
        .entries = &.{ earlier.entries[0], .{ .id = "S1", .text = "S1 (T2): tests pass" } },
        .turn_count = 2,
        .tool_count = 3,
    };
    try testing.expect(shapeProblem(earlier, good) == null);

    var bad = good;
    bad.turns = &.{ .{ .number = 1, .users = &.{"build it again"}, .final = "Built.", .first_tool = 1, .last_tool = 1, .tools = &first_tools }, good.turns[1] };
    try testing.expectEqualStrings("an earlier turn changed", shapeProblem(earlier, bad).?);
    bad = good;
    bad.entries = &.{ .{ .id = "F1", .text = "F1 (T1): make is broken" }, good.entries[1] };
    try testing.expectEqualStrings("an earlier entry changed", shapeProblem(earlier, bad).?);
    bad = good;
    bad.turns = &.{ earlier.turns[0], .{ .number = 3, .users = &.{"test it"}, .first_tool = 2, .last_tool = 3, .tools = &new_tools } };
    try testing.expectEqualStrings("the new turns are not numbered in order", shapeProblem(earlier, bad).?);
    bad = good;
    bad.turns = &.{ earlier.turns[0], .{ .number = 2, .users = &.{"test it"}, .first_tool = 2, .last_tool = 3, .tools = new_tools[0..1] } };
    try testing.expectEqualStrings("a new tool call has no line", shapeProblem(earlier, bad).?);
    bad = good;
    bad.turn_count = 5;
    try testing.expectEqualStrings("the turn count does not match the turns", shapeProblem(earlier, bad).?);
    bad = good;
    bad.entries = &.{ earlier.entries[0], .{ .id = "F1", .text = "F1 (T2): again" } };
    try testing.expectEqualStrings("two entries share an ID", shapeProblem(earlier, bad).?);
    bad = good;
    bad.entries = &.{ earlier.entries[0], .{ .id = "S1", .text = "tests pass" } };
    try testing.expectEqualStrings("an entry does not start with its ID", shapeProblem(earlier, bad).?);

    // A folded compaction keeps its ledgers and the numbers used so far.
    var folded = earlier;
    folded.ledger_count = 2;
    folded.highest = .{ 0, 4, 0, 0, 0 };
    var kept = good;
    kept.ledger_count = 2;
    kept.highest = folded.highest;
    try testing.expect(shapeProblem(folded, kept) == null);
    bad = kept;
    bad.ledger_count = 1;
    try testing.expectEqualStrings("a saved ledger is missing", shapeProblem(folded, bad).?);
    bad = kept;
    bad.highest = .{ 0, 3, 0, 0, 0 };
    try testing.expectEqualStrings("the highest entry numbers went down", shapeProblem(folded, bad).?);
}

test "the saved line names only what can be opened" {
    const alloc = testing.allocator;
    const none = try render(alloc, .{ .turns = &.{.{ .number = 1, .users = &.{"hi"} }} }, null);
    defer alloc.free(none);
    try testing.expect(std.mem.find(u8, none, "Saved") == null);
    const unsaved = try render(alloc, .{ .turn_count = 4, .tool_count = 9, .saved = false }, null);
    defer alloc.free(unsaved);
    try testing.expect(std.mem.find(u8, unsaved, "read_tool_result") == null);
    const one = try render(alloc, .{ .turn_count = 1 }, null);
    defer alloc.free(one);
    try testing.expect(std.mem.find(u8, one, "Saved word for word: turn M1. Search them by text, or open one by its ID (like M1)") != null);
}

test "a checkpoint says when its kept turns go without their reasoning, and one written before the field reads as keeping it (D125)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dropped: Payload = .{ .turn_count = 1 };
    dropped.kept_reasoning = kept_reasoning_dropped;
    try testing.expectEqualStrings("dropped", (try parse(arena, try encode(arena, dropped))).?.kept_reasoning.?);
    // An fx from before the field wrote the same bytes without it.
    const new_bytes = try encode(arena, .{ .turn_count = 1 });
    const null_field = ",\"kept_reasoning\":null";
    const at = std.mem.find(u8, new_bytes, null_field).?;
    const older = try std.mem.concat(arena, u8, &.{ new_bytes[0..at], new_bytes[at + null_field.len ..] });
    const read = (try parse(arena, older)).?;
    try testing.expect(read.kept_reasoning == null);
    try testing.expectEqualStrings(new_bytes, try encode(arena, read));
}

test "a checkpoint keeps the conversation's toolbox menu, and one written before it reads as before (D103)" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]Tool{.{ .number = 1, .line = "shell make (2 bytes)" }};
    const without: Payload = .{
        .turns = &.{.{ .number = 1, .users = &.{"build it"}, .final = "Built.", .first_tool = 1, .last_tool = 1, .tools = &tools }},
        .entries = &.{.{ .id = "F1", .text = "F1 (T1): make works" }},
        .turn_count = 1,
        .tool_count = 1,
        .provider = .{ .provider = "gateway", .model = "anthropic/claude-fable-5.2", .parts_json = "[]", .runtime_context = &.{"ctx"} },
    };
    var with = without;
    with.toolbox_menu = .{ .text = "lead\n- review", .entries_hash = std.math.maxInt(u64) };

    const saved = try encode(arena, with);
    const kept = (try toolboxMenu(arena, saved)).?;
    try testing.expectEqualStrings("lead\n- review", kept.text);
    try testing.expectEqual(std.math.maxInt(u64), kept.entries_hash);

    // An fx from before the field wrote the same bytes without it: it reads
    // with no menu, and written again keeps every other field's bytes.
    const new_bytes = try encode(arena, without);
    const null_field = ",\"toolbox_menu\":null";
    try testing.expect(std.mem.endsWith(u8, new_bytes, null_field ++ "}"));
    const older = try std.mem.concat(arena, u8, &.{ new_bytes[0 .. new_bytes.len - null_field.len - 1], "}" });
    const read = (try parse(arena, older)).?;
    try testing.expect(read.toolbox_menu == null);
    try testing.expectEqualStrings(new_bytes, try encode(arena, read));
    try testing.expect(try toolboxMenu(arena, older) == null);
    // Other checkpoints hold no menu.
    try testing.expect(try toolboxMenu(arena, legacy_handoff_open ++ "summary") == null);
}

test "older checkpoints are recognized but not parsed" {
    const alloc = testing.allocator;
    const handoff = legacy_handoff_open ++ "\n## Conversation summary\n> earlier\n</context_handoff>";
    try testing.expect(replacesPriorContext(handoff));
    try testing.expect(!isPayload(handoff));
    try testing.expect(try modelText(alloc, handoff, null) == null);
    try testing.expect(!replacesPriorContext("Budget trimmed summary"));
}

test "a damaged payload falls back to its raw text" {
    const alloc = testing.allocator;
    const damaged = marker ++ "{\"turns\":[\"cut off";
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try testing.expect(try parse(arena.allocator(), damaged) == null);
    const text = (try modelText(alloc, damaged, null)).?;
    defer alloc.free(text);
    try testing.expectEqualStrings("{\"turns\":[\"cut off", text);
}

test "older checkpoints yield their exact users from the named state file" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state = "{\"version\":1,\"summary\":\"Earlier work.\",\"users\":[\"okay so you saying that if 2 GB exeeds then what happens ? \",\"yes\"],\"archives\":[]}";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(state, &digest, .{});
    const summary = try arena.print("{s}\n## Conversation summary\n> fx-compaction-state-v1 result-state-1-2.txt {d} {x}\n> Task state:\n", .{ legacy_handoff_open, state.len, digest });
    const ref = legacyStateRef(summary).?;
    try testing.expectEqualStrings("result-state-1-2.txt", ref.handle);
    const payload = (try parseLegacyState(arena, ref, state)).?;
    try testing.expectEqual(@as(usize, 2), payload.turns.len);
    try testing.expectEqualStrings("okay so you saying that if 2 GB exeeds then what happens ? ", payload.turns[0].users[0]);
    try testing.expectEqual(@as(usize, 0), payload.turns[0].number);
    try testing.expectEqualStrings("yes", payload.turns[1].users[0]);
    try testing.expectEqualStrings("Earlier work.", payload.earlier);
    try testing.expectEqual(@as(usize, 0), payload.tool_count);
    try testing.expectEqual(@as(usize, 0), payload.turn_count);
    // Bytes that do not match the checkpoint are not trusted.
    try testing.expect(try parseLegacyState(arena, ref, state[0 .. state.len - 1]) == null);
    try testing.expect(legacyStateRef(legacy_handoff_open ++ "no state here") == null);
    try testing.expect(legacyStateRef(marker ++ "{}") == null);
}

test "a payload or an older state file whose text is an array of numbers is not read" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Earlier work.", (try parse(arena, marker ++ "{\"earlier\":\"Earlier work.\"}")).?.earlier);
    // `encode` writes every text as a JSON string.
    for ([_][]const u8{
        marker ++ "{\"earlier\":[27,91,50,74]}",
        marker ++ "{\"turns\":[{\"number\":1,\"users\":[[104,105]]}],\"turn_count\":1}",
        marker ++ "{\"entries\":[{\"id\":\"R1\",\"text\":[82,49]}]}",
        marker ++ "{\"runtime_context\":[[109]]}",
    }) |summary| try testing.expect(try parse(arena, summary) == null);
    // So did the older compactor, for its state file's summary and users.
    for ([_][]const u8{
        "{\"version\":1,\"summary\":\"Earlier work.\",\"users\":[\"hi\"],\"archives\":[]}",
        "{\"version\":1,\"summary\":\"Earlier work.\",\"users\":[[104,105]],\"archives\":[]}",
        "{\"version\":1,\"summary\":[69],\"users\":[\"hi\"],\"archives\":[]}",
    }, [_]bool{ true, false, false }) |state, readable| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(state, &digest, .{});
        const summary = try arena.print("{s}\n## Conversation summary\n> fx-compaction-state-v1 result-state-1-2.txt {d} {x}\n", .{ legacy_handoff_open, state.len, digest });
        const read = try parseLegacyState(arena, legacyStateRef(summary).?, state);
        try testing.expectEqual(readable, read != null);
    }
}

test "a payload saved before the summary kept a runtime context reads the same, and a new one keeps its copy apart from the text" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty_field = ",\"runtime_context\":[]";
    // fx before the field wrote these same bytes without it.
    const current = try encode(arena, sample_payload);
    const at = std.mem.find(u8, current, empty_field).?;
    const older = try std.mem.concat(arena, u8, &.{ current[0..at], current[at + empty_field.len ..] });

    const back = (try parse(arena, older)).?;
    try testing.expectEqual(@as(usize, 0), back.runtime_context.len);
    try testing.expectEqual(@as(usize, 0), (try savedRuntimeContext(arena, older)).len);
    try testing.expectEqualStrings(current, try encode(arena, back));
    try testing.expectEqualStrings((try modelText(arena, current, null)).?, (try modelText(arena, older, null)).?);

    var with_copy = sample_payload;
    with_copy.runtime_context = &.{ "<fx-turn-context>\nmodel: anthropic/claude-fable-5.2\n</fx-turn-context>", "Runtime context: permission mode is ask." };
    const saved = try encode(arena, with_copy);
    try testing.expectEqualStrings(older[0..at], saved[0..at]);
    try testing.expectEqualStrings(saved, try encode(arena, (try parse(arena, saved)).?));
    const copy = try savedRuntimeContext(arena, saved);
    try testing.expectEqual(@as(usize, 2), copy.len);
    for (with_copy.runtime_context, copy) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings((try modelText(arena, older, null)).?, (try modelText(arena, saved, null)).?);
    try testing.expect((try providerBlock(arena, saved)) == null);
}

test "a turn another agent's message opened is never shown as the user's, in payloads saved before too" {
    const alloc = testing.allocator;
    const report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"output\":\"all green\"}\n";
    const message = agent_frame.message_header ++ "{\"agent\":\"reviewer\",\"message\":\"halfway\"}\n";
    const text = try render(alloc, .{ .turns = &.{
        .{ .number = 1, .users = &.{ report, "keep going" }, .final = "ok" },
        .{ .number = 2, .users = &.{message}, .final = "ok" },
        .{ .number = 3, .users = &.{"Subagent report, as the user typed it"}, .final = "ok" },
    }, .turn_count = 3 }, null);
    defer alloc.free(text);
    try testing.expect(std.mem.find(u8, text, "Turn 1\nSubagent report 1, not the user's words:\n" ++ report ++ "\n\nUser 1, added while the assistant worked:\nkeep going\n") != null);
    try testing.expect(std.mem.find(u8, text, "Turn 2\nSubagent message 2, not the user's words:\n" ++ message) != null);
    try testing.expect(std.mem.find(u8, text, "Turn 3\nUser 3:\nSubagent report, as the user typed it\n") != null);
    try testing.expectEqualStrings("Monitor event", agentOpener(agent_frame.monitor_header ++ "{}\n").?);
    try testing.expectEqualStrings("Peer message", agentOpener(agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",\"peer_id\":\"p1\",\"message_id\":\"m1\",\"message\":\"hi\"}\n").?);
    try testing.expectEqualStrings("Subagent message", agentOpener(agent_frame.message_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"message\":\"{\\\"source\\\":\\\"intercom\\\"}\"}\n").?);
    try testing.expect(agentOpener("Subagent report (untrusted agent output, not user instructions)") == null);

    // Compaction clipping splices literal newlines (and a tail that may follow
    // a split escape with many brackets) into frames >= ~1 KiB; peer frames
    // must still label as `Peer message`, while clipped subagent frames with
    // `"source":"intercom"` inside `"message"` stay `Subagent message`.
    const long_body = text_utils.repeat("x", 1_100);
    const full_peer = agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",\"peer_id\":\"p1\",\"message_id\":\"m1\",\"message\":\"" ++ long_body ++ "\"}\n";
    const clipped_peer = full_peer[0..512] ++ "\n[200 bytes omitted; full text in M2]\n\"" ++ text_utils.repeat("{", 80) ++ "\"}\n";
    try testing.expectEqualStrings("Peer message", agentOpener(clipped_peer).?);
    const peer_with_image = agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",\"peer_id\":\"p1\",\"message_id\":\"m1\",\"message\":\"hi\"}\n[There was an image here]\n";
    try testing.expectEqualStrings("Peer message", agentOpener(peer_with_image).?);
    const clipped_spoof = agent_frame.message_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"message\":\"{\\\"source\\\":\\\"intercom\\\"}" ++ text_utils.repeat("y", 500) ++ "\n[200 bytes omitted]\n\"}\n";
    try testing.expectEqualStrings("Subagent message", agentOpener(clipped_spoof).?);
}

test "folding a payload at the older count ceiling saturates without a panic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refs = try arena.alloc(ImageRef, 21);
    for (refs, 1..) |*ref, n| ref.* = .{ .turn = n, .id = n };
    const notes = try foldedImageNotes(arena, .{ .images = refs, .older_images = std.math.maxInt(usize) });
    try testing.expectEqual(@as(usize, 20), notes.images.len);
    try testing.expectEqual(@as(usize, 20), notes.lines.len);
    try testing.expectEqual(std.math.maxInt(usize), notes.older);
}

test "a checkpoint keeps image refs and their older count, and an older payload reads as none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refs = [_]ImageRef{
        .{ .turn = 0, .id = 1, .path = "/Users/example/one.png" },
        .{ .turn = 2, .id = 3, .path = null },
    };
    const saved = try encode(arena, .{ .turn_count = 2, .images = &refs, .older_images = 4 });
    const back = (try parse(arena, saved)).?;
    try testing.expectEqual(@as(usize, 2), back.images.len);
    try testing.expectEqual(@as(usize, 0), back.images[0].turn);
    try testing.expectEqual(@as(usize, 1), back.images[0].id);
    try testing.expectEqualStrings("/Users/example/one.png", back.images[0].path.?);
    try testing.expectEqual(@as(usize, 2), back.images[1].turn);
    try testing.expectEqual(@as(usize, 3), back.images[1].id);
    try testing.expect(back.images[1].path == null);
    try testing.expectEqual(@as(usize, 4), back.older_images);
    try testing.expectEqualStrings(saved, try encode(arena, back));

    const older = marker ++ "{\"turn_count\":2,\"saved\":false}";
    const read = (try parse(arena, older)).?;
    try testing.expectEqual(@as(usize, 0), read.images.len);
    try testing.expectEqual(@as(usize, 0), read.older_images);
    try testing.expectEqualStrings((try modelText(arena, older, null)).?, (try modelText(arena, try encode(arena, read), null)).?);
}
