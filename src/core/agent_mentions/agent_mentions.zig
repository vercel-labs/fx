//! Mention-name tokenization, validation, immutable `session_id` binding, and
//! `<agent_mentions>` context-block formatting for the composer's `@` picker
//! (`src/core/input/mention_picker.zig`).
//!
//! Only a row picked in the composer binds a peer's immutable `Contact.id` /
//! `session_id`; typed or pasted `@handle` text stays plain. This module
//! performs no I/O, reads no clock, keeps no global state, and imports only
//! `std` and `../shared/mem_utils.zig`.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;

/// How a mentioned agent relates to the agent receiving the prompt.
pub const Relation = enum { subagent, peer };

/// Maximum picked mentions carried by a single prompt. Later picks stay plain.
pub const max_refs_per_prompt: usize = 32;
/// The longest agent or session id a mention keeps.
pub const max_id_bytes: usize = 128;
/// The longest subagent name or peer handle (`[a-z0-9_-]`, plus interior `.`
/// for disambiguated peer handles such as `handle.<id4>`).
pub const max_name_bytes: usize = 64;
/// The text a mention inserts for the parent row: the name of the existing
/// route to it (`message{agent: "parent"}`).
pub const parent_mention_name = "parent";
/// Opening tag of every formatted `<agent_mentions>` block. Matches
/// `agent_mentions_tag` in `src/core/shared/model_context_encoding.zig`.
pub const note_heading = "<agent_mentions>";
const note_footer = "</agent_mentions>";

/// One immutable mention binding anchored to `[start, start + len)` (`@label`).
/// When stored in a list via `bindOnPick` or copied via `dupeRefs`, the owner
/// holds heap-allocated `id` and `label` slices; free with `freeRef`/`freeRefs`.
pub const Ref = struct {
    start: usize,
    len: usize,
    relation: Relation,
    /// Immutable target identifier (`Contact.id` / `session_id` for peers).
    id: []const u8,
    /// Displayed handle without the leading `@`.
    label: []const u8,
};

/// Liveness probed for a bound peer at context entry (never frozen at submit).
pub const PeerState = enum { working, idle, exited };

/// One resolved peer passed to `formatContextBlock`. Slices are borrowed.
pub const ResolvedPeer = struct {
    session_id: []const u8,
    handle: []const u8,
    state: PeerState,
};

fn isNameByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or
        (byte >= 'A' and byte <= 'Z') or
        (byte >= '0' and byte <= '9') or
        byte == '_' or byte == '-';
}

fn isAgentNameByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or
        byte == '_' or byte == '-';
}

/// Whether `text[index]` continues a mention name: any `[a-zA-Z0-9_-]`, or an
/// interior `.` immediately followed by `[a-zA-Z0-9_-]` (for `handle.<id4>`).
fn continuesNameAt(text: []const u8, index: usize) bool {
    if (index >= text.len) return false;
    if (isNameByte(text[index])) return true;
    return text[index] == '.' and index + 1 < text.len and isNameByte(text[index + 1]);
}

/// Whether `text` reads `@name` starting at `at` and ending at a byte that
/// cannot continue a mention name. Trailing `.` ends the mention rather than
/// extending it; interior `.` followed by `[a-zA-Z0-9_-]` continues it.
pub fn readsIn(text: []const u8, at: usize, name: []const u8) bool {
    if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.') return false;
    const end = std.math.add(usize, at, 1 + name.len) catch return false;
    if (end > text.len) return false;
    if (text[at] != '@' or !std.mem.eql(u8, text[at + 1 .. end], name)) return false;
    return !continuesNameAt(text, end);
}

/// Whether `name` is a subagent name fx gives (`[a-z0-9_-]`, up to
/// `max_name_bytes`). Strict: never allows `.`.
pub fn isAgentName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (!isAgentNameByte(byte)) return false;
    }
    return true;
}

/// Whether `name` is a peer handle (`[a-z0-9_-]` with interior-only `.`
/// followed by `[a-z0-9_-]`, up to `max_name_bytes`), such as `calm-fox` or
/// `calm-fox.a1b2`. Rejects leading `.`, trailing `.`, and consecutive `..`.
pub fn isPeerHandle(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name, 0..) |byte, i| {
        if (byte == '.') {
            if (i == 0 or i + 1 == name.len or !isAgentNameByte(name[i + 1])) return false;
            continue;
        }
        if (!isAgentNameByte(byte)) return false;
    }
    return true;
}

/// Whether `id` is a valid session or agent id: 1 to `max_id_bytes` of ASCII
/// letters, digits, `.`, `_`, and `-`, not starting with `.` (matches
/// `intercom.validId`).
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes or id[0] == '.') return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return false;
    }
    return true;
}

/// Frees the owned `id` and `label` slices of a single `Ref`.
pub fn freeRef(alloc: Allocator, ref: Ref) void {
    alloc.free(ref.id);
    alloc.free(ref.label);
}

/// Duplicates `refs` into `alloc`, capped at `max_refs_per_prompt`. Caller
/// owns the returned slice and each entry's `id`/`label`; free with `freeRefs`.
pub fn dupeRefs(alloc: Allocator, refs: []const Ref) Allocator.Error![]Ref {
    const kept = refs[0..@min(refs.len, max_refs_per_prompt)];
    if (kept.len == 0) return &.{};
    const copies = try alloc.alloc(Ref, kept.len);
    var copied: usize = 0;
    errdefer {
        for (copies[0..copied]) |ref| freeRef(alloc, ref);
        alloc.free(copies);
    }
    for (kept, copies) |ref, *copy| {
        const id = try alloc.dupe(u8, ref.id);
        errdefer alloc.free(id);
        const label = try alloc.dupe(u8, ref.label);
        copy.* = .{
            .start = ref.start,
            .len = ref.len,
            .relation = ref.relation,
            .id = id,
            .label = label,
        };
        copied += 1;
    }
    return copies;
}

/// Frees every `Ref` in `refs` and the backing slice when non-empty.
pub fn freeRefs(alloc: Allocator, refs: []const Ref) void {
    for (refs) |ref| freeRef(alloc, ref);
    if (refs.len > 0) alloc.free(refs);
}

/// Frees all owned `Ref` entries in `refs` and retains capacity.
pub fn clearRefs(alloc: Allocator, refs: *std.ArrayList(Ref)) void {
    for (refs.items) |ref| freeRef(alloc, ref);
    refs.clearRetainingCapacity();
}

/// Frees all owned `Ref` entries in `refs` and releases its backing buffer.
pub fn deinitRefs(alloc: Allocator, refs: *std.ArrayList(Ref)) void {
    clearRefs(alloc, refs);
    refs.deinit(alloc);
}

fn labelValidFor(relation: Relation, label: []const u8) bool {
    return switch (relation) {
        .peer => isPeerHandle(label),
        .subagent => isAgentName(label),
    };
}

/// Records an immutable mention binding when picking a row from the `@` list.
/// Enforces `max_refs_per_prompt` (32), validates `id`, `label`, and
/// `len == 1 + label.len`, and replaces any existing overlapping span. Copies
/// `ref.id` and `ref.label` atomically before mutating `refs`. Returns `false`
/// when `ref` is invalid or adding it would exceed `max_refs_per_prompt`.
pub fn bindOnPick(alloc: Allocator, refs: *std.ArrayList(Ref), ref: Ref) Allocator.Error!bool {
    if (!validId(ref.id) or !labelValidFor(ref.relation, ref.label)) return false;
    if (ref.len != 1 + ref.label.len) return false;
    const ref_end = std.math.add(usize, ref.start, ref.len) catch return false;

    var overlap_count: usize = 0;
    for (refs.items) |existing| {
        const existing_end = existing.start +| existing.len;
        if (existing.start < ref_end and ref.start < existing_end) overlap_count += 1;
    }
    if (refs.items.len - overlap_count >= max_refs_per_prompt) return false;

    const owned_id = try alloc.dupe(u8, ref.id);
    errdefer alloc.free(owned_id);
    const owned_label = try alloc.dupe(u8, ref.label);
    errdefer alloc.free(owned_label);
    if (overlap_count == 0) try refs.ensureUnusedCapacity(alloc, 1);

    var index: usize = 0;
    while (index < refs.items.len) {
        const existing = refs.items[index];
        const existing_end = existing.start +| existing.len;
        if (existing.start < ref_end and ref.start < existing_end) {
            freeRef(alloc, refs.orderedRemove(index));
            continue;
        }
        index += 1;
    }

    var insert_at: usize = 0;
    while (insert_at < refs.items.len and refs.items[insert_at].start < ref.start) : (insert_at += 1) {}
    refs.insertAssumeCapacity(insert_at, .{
        .start = ref.start,
        .len = ref.len,
        .relation = ref.relation,
        .id = owned_id,
        .label = owned_label,
    });
    return true;
}

/// Reconciles `refs` across a single edit from `old_text` to `new_text`.
/// Shifts bindings after earlier edits, drops and frees any binding whose span
/// was touched/deleted or no longer reads `@label` at its shifted offset, and
/// preserves immutable `id` values unchanged when untouched.
pub fn reconcileEdits(
    alloc: Allocator,
    refs: *std.ArrayList(Ref),
    old_text: []const u8,
    new_text: []const u8,
) void {
    if (refs.items.len == 0) return;
    const min_len = @min(old_text.len, new_text.len);
    var prefix: usize = 0;
    while (prefix < min_len and old_text[prefix] == new_text[prefix]) : (prefix += 1) {}
    var suffix: usize = 0;
    const max_suffix = min_len - prefix;
    while (suffix < max_suffix and
        old_text[old_text.len - 1 - suffix] == new_text[new_text.len - 1 - suffix]) : (suffix += 1)
    {}
    const old_edit_start = prefix;
    const old_edit_end = old_text.len - suffix;
    const new_edit_end = new_text.len - suffix;

    var index: usize = 0;
    while (index < refs.items.len) {
        const ref = &refs.items[index];
        const end = std.math.add(usize, ref.start, ref.len) catch {
            freeRef(alloc, refs.orderedRemove(index));
            continue;
        };
        if (ref.len != 1 + ref.label.len or end > old_text.len) {
            freeRef(alloc, refs.orderedRemove(index));
            continue;
        }
        const new_start: usize = if (old_edit_end <= ref.start)
            (ref.start - old_edit_end) + new_edit_end
        else if (end <= old_edit_start)
            ref.start
        else {
            freeRef(alloc, refs.orderedRemove(index));
            continue;
        };
        if (!readsIn(new_text, new_start, ref.label)) {
            freeRef(alloc, refs.orderedRemove(index));
            continue;
        }
        ref.start = new_start;
        index += 1;
    }
}

const EncodedPeer = struct {
    session_id: []const u8,
    handle: []const u8,
    state: []const u8,
};

/// Formats an `<agent_mentions>` block containing a compact JSON array of
/// validated `session_id`, `handle`, and `state` (`working` | `idle` |
/// `exited`) fields only (no raw user text, title, or body). Entries with
/// invalid `session_id` or `handle` (including empty values) are dropped,
/// duplicate `session_id`s keep the first entry, and at most
/// `max_refs_per_prompt` entries are written. Returns `null` when `resolved` is
/// empty or no valid entries remain. Because `validId` and `isPeerHandle` allow
/// only `[A-Za-z0-9._-]`, no emitted value can inject markup, control bytes, or
/// JSON delimiters. Caller owns the returned slice.
pub fn formatContextBlock(alloc: Allocator, resolved: []const ResolvedPeer) Allocator.Error!?[]u8 {
    if (resolved.len == 0) return null;
    var items: [max_refs_per_prompt]EncodedPeer = undefined;
    var count: usize = 0;
    outer: for (resolved) |entry| {
        if (count == max_refs_per_prompt) break;
        if (!validId(entry.session_id) or !isPeerHandle(entry.handle)) continue;
        for (items[0..count]) |earlier| {
            if (std.mem.eql(u8, earlier.session_id, entry.session_id)) continue :outer;
        }
        items[count] = .{
            .session_id = entry.session_id,
            .handle = entry.handle,
            .state = @tagName(entry.state),
        };
        count += 1;
    }
    if (count == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    writeContextBlock(&out.writer, items[0..count]) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn writeContextBlock(writer: *std.Io.Writer, items: []const EncodedPeer) std.Io.Writer.Error!void {
    try writer.writeAll(note_heading ++ "\n");
    try std.json.Stringify.value(items, .{}, writer);
    try writer.writeAll("\n" ++ note_footer);
}

test "agent names stay strict while peer handles allow interior dot only" {
    try std.testing.expect(isAgentName("reviewer_2-b"));
    try std.testing.expect(!isAgentName(""));
    try std.testing.expect(!isAgentName("Reviewer"));
    try std.testing.expect(!isAgentName("a b"));
    try std.testing.expect(!isAgentName("round-yak.22f7"));

    try std.testing.expect(isPeerHandle("round-yak"));
    try std.testing.expect(isPeerHandle("round-yak.22f7"));
    try std.testing.expect(isPeerHandle("a.b_1-c"));
    try std.testing.expect(!isPeerHandle(""));
    try std.testing.expect(!isPeerHandle("."));
    try std.testing.expect(!isPeerHandle(".round-yak"));
    try std.testing.expect(!isPeerHandle("round-yak."));
    try std.testing.expect(!isPeerHandle("round-yak.22f7."));
    try std.testing.expect(!isPeerHandle("round..yak"));
    try std.testing.expect(!isPeerHandle("Round-Yak"));
    try std.testing.expect(!isPeerHandle("round yak"));
    try std.testing.expect(!isPeerHandle("round/yak"));

    const longest: [max_name_bytes]u8 = @splat('a');
    const too_long: [max_name_bytes + 1]u8 = @splat('a');
    try std.testing.expect(isAgentName(&longest));
    try std.testing.expect(!isAgentName(&too_long));
    try std.testing.expect(isPeerHandle(&longest));
    try std.testing.expect(!isPeerHandle(&too_long));
}

test "readsIn accepts interior handle dot and treats trailing dot as a boundary" {
    try std.testing.expect(readsIn("ask @round-yak.22f7 now", 4, "round-yak.22f7"));
    try std.testing.expect(readsIn("ask @round-yak.22f7.", 4, "round-yak.22f7"));
    try std.testing.expect(!readsIn("ask @round-yak.22f7 now", 4, "round-yak"));
    try std.testing.expect(!readsIn("ask @round-yak.A1B2 now", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak.", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak. next", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak..", 4, "round-yak"));
    try std.testing.expect(!readsIn("ask @round-yak.", 4, "round-yak."));
    try std.testing.expect(!readsIn("ask @.round-yak", 4, ".round-yak"));
    try std.testing.expect(!readsIn("ask @reviewer2", 4, "reviewer"));
    try std.testing.expect(!readsIn("ask @reviewer", 3, "reviewer"));
    try std.testing.expect(!readsIn("ask @reviewer", 13, "reviewer"));
    try std.testing.expect(!readsIn("ask @", 4, ""));
}

test "bindOnPick enforces max_refs_per_prompt of 32, replaces overlaps, and rejects invalid refs" {
    const alloc = std.testing.allocator;
    var refs: std.ArrayList(Ref) = .empty;
    defer deinitRefs(alloc, &refs);

    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 4, .relation = .peer, .id = "", .label = "fox" }));
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 4, .relation = .peer, .id = ".hidden", .label = "fox" }));
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 4, .relation = .peer, .id = "bad/id", .label = "fox" }));
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 4, .relation = .peer, .id = "s1", .label = "Fox" }));
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 5, .relation = .peer, .id = "s1", .label = "fox" }));
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{ .start = 0, .len = 6, .relation = .subagent, .id = "s1", .label = "a.b12" }));
    try std.testing.expectEqual(@as(usize, 0), refs.items.len);

    var id_buf: [16]u8 = undefined;
    for (0..max_refs_per_prompt) |i| {
        const id = try std.mem.print(&id_buf, "sess-{d}", .{i});
        try std.testing.expect(try bindOnPick(alloc, &refs, .{
            .start = i * 6,
            .len = 4,
            .relation = .peer,
            .id = id,
            .label = "fox",
        }));
    }
    try std.testing.expectEqual(@as(usize, 32), refs.items.len);

    // 33rd non-overlapping pick is refused.
    try std.testing.expect(!try bindOnPick(alloc, &refs, .{
        .start = max_refs_per_prompt * 6,
        .len = 4,
        .relation = .peer,
        .id = "sess-32",
        .label = "fox",
    }));
    try std.testing.expectEqual(@as(usize, 32), refs.items.len);

    // Replacing one overlapping span at the cap succeeds and updates the immutable id.
    try std.testing.expect(try bindOnPick(alloc, &refs, .{
        .start = 6,
        .len = 4,
        .relation = .peer,
        .id = "sess-replaced",
        .label = "owl",
    }));
    try std.testing.expectEqual(@as(usize, 32), refs.items.len);
    try std.testing.expectEqualStrings("sess-replaced", refs.items[1].id);
    try std.testing.expectEqualStrings("owl", refs.items[1].label);

    // Overlapping span across two existing entries ([6, 10) and [12, 16)) collapses both into one.
    try std.testing.expect(try bindOnPick(alloc, &refs, .{
        .start = 9,
        .len = 9,
        .relation = .peer,
        .id = "sess-merged",
        .label = "calm-fox",
    }));
    try std.testing.expectEqual(@as(usize, 31), refs.items.len);
    try std.testing.expectEqualStrings("sess-merged", refs.items[1].id);
}

test "reconcileEdits shifts on earlier edits, preserves id, and drops edited or deleted spans" {
    const alloc = std.testing.allocator;
    var refs: std.ArrayList(Ref) = .empty;
    defer deinitRefs(alloc, &refs);

    try std.testing.expect(try bindOnPick(alloc, &refs, .{
        .start = 4,
        .len = "@round-yak.22f7".len,
        .relation = .peer,
        .id = "sess-example-1",
        .label = "round-yak.22f7",
    }));
    try std.testing.expect(try bindOnPick(alloc, &refs, .{
        .start = "ask @round-yak.22f7 and ".len,
        .len = "@calm-fox".len,
        .relation = .peer,
        .id = "sess-example-2",
        .label = "calm-fox",
    }));

    // Insert before both: shifts both, keeps immutable ids.
    reconcileEdits(alloc, &refs, "ask @round-yak.22f7 and @calm-fox", "please ask @round-yak.22f7 and @calm-fox");
    try std.testing.expectEqual(@as(usize, 2), refs.items.len);
    try std.testing.expectEqual(@as(usize, "please ask ".len), refs.items[0].start);
    try std.testing.expectEqualStrings("sess-example-1", refs.items[0].id);
    try std.testing.expectEqual(@as(usize, "please ask @round-yak.22f7 and ".len), refs.items[1].start);

    // Edit trailing punctuation: kept.
    reconcileEdits(alloc, &refs, "please ask @round-yak.22f7 and @calm-fox", "please ask @round-yak.22f7 and @calm-fox!");
    try std.testing.expectEqual(@as(usize, 2), refs.items.len);

    // Extend second handle with name char: dropped, first stays.
    reconcileEdits(alloc, &refs, "please ask @round-yak.22f7 and @calm-fox!", "please ask @round-yak.22f7 and @calm-fox2!");
    try std.testing.expectEqual(@as(usize, 1), refs.items.len);
    try std.testing.expectEqualStrings("sess-example-1", refs.items[0].id);

    // Delete earlier bytes, then trailing bytes: shifts backward and stays bound.
    reconcileEdits(alloc, &refs, "please ask @round-yak.22f7 and @calm-fox2!", "@round-yak.22f7 and @calm-fox2!");
    try std.testing.expectEqual(@as(usize, 1), refs.items.len);
    try std.testing.expectEqual(@as(usize, 0), refs.items[0].start);
    reconcileEdits(alloc, &refs, "@round-yak.22f7 and @calm-fox2!", "@round-yak.22f7");
    try std.testing.expectEqual(@as(usize, 1), refs.items.len);
    try std.testing.expectEqual(@as(usize, 0), refs.items[0].start);

    // Edit inside span: dropped.
    reconcileEdits(alloc, &refs, "@round-yak.22f7", "@round-yk.22f7");
    try std.testing.expectEqual(@as(usize, 0), refs.items.len);

    // Plain typed/pasted `@handle` text is never auto-bound on reconcile.
    reconcileEdits(alloc, &refs, "", "hi @round-yak.22f7");
    try std.testing.expectEqual(@as(usize, 0), refs.items.len);
}

test "formatContextBlock emits validated session_id, handle, and state only and rejects invalid entries" {
    const alloc = std.testing.allocator;
    try std.testing.expect(try formatContextBlock(alloc, &.{}) == null);
    try std.testing.expect(try formatContextBlock(alloc, &.{
        .{ .session_id = "bad\nid", .handle = "calm-fox", .state = .idle },
        .{ .session_id = "bad</agent_mentions>", .handle = "calm-fox", .state = .idle },
        .{ .session_id = ".leading-dot", .handle = "calm-fox", .state = .working },
        .{ .session_id = "sess-ok", .handle = "", .state = .idle },
        .{ .session_id = "sess-ok", .handle = "Bad-Handle", .state = .idle },
        .{ .session_id = "sess-ok", .handle = "fox</agent_mentions>", .state = .working },
    }) == null);

    const resolved = [_]ResolvedPeer{
        .{ .session_id = "sess-example-1", .handle = "round-yak.22f7", .state = .working },
        .{ .session_id = "sess-example-1", .handle = "round-yak.22f7", .state = .exited },
        .{ .session_id = "sess-bad\"quote", .handle = "calm-fox", .state = .idle },
        .{ .session_id = "sess-example-2", .handle = "calm-fox", .state = .idle },
        .{ .session_id = "sess-example-3", .handle = "swift-owl", .state = .exited },
    };
    const block = (try formatContextBlock(alloc, &resolved)).?;
    defer alloc.free(block);
    try std.testing.expectEqualStrings(
        "<agent_mentions>\n" ++
            "[{\"session_id\":\"sess-example-1\",\"handle\":\"round-yak.22f7\",\"state\":\"working\"}," ++
            "{\"session_id\":\"sess-example-2\",\"handle\":\"calm-fox\",\"state\":\"idle\"}," ++
            "{\"session_id\":\"sess-example-3\",\"handle\":\"swift-owl\",\"state\":\"exited\"}]\n" ++
            "</agent_mentions>",
        block,
    );
}

test "bindOnPick and dupeRefs are atomic across allocation failures" {
    const sample = [_]Ref{
        .{ .start = 0, .len = "@calm-fox".len, .relation = .peer, .id = "sess-1", .label = "calm-fox" },
        .{ .start = 10, .len = "@swift-owl".len, .relation = .peer, .id = "sess-2", .label = "swift-owl" },
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator, refs: []const Ref) !void {
            const copies = try dupeRefs(alloc, refs);
            defer freeRefs(alloc, copies);
            var list: std.ArrayList(Ref) = .empty;
            defer deinitRefs(alloc, &list);
            for (refs) |ref| _ = try bindOnPick(alloc, &list, ref);
        }
    }.run, .{&sample});
}
