//! Reads one control file, or one tree of them, from disk as a list of entries that the guard compares and puts back.
//! The only I/O of the guard's reading side. A path is never followed through a symlink: a link where a file belongs
//! is an entry of its own kind, so it can never stand in for the file.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const items = @import("items.zig");

/// What fx found at one path, cheap to compare: a change of any field means the content may have changed.
pub const StatKey = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,
    ctime: std.Io.Timestamp,
    kind: std.Io.File.Kind,
    /// A `chmod` moves only the change time, which Linux takes from a clock of a few milliseconds' steps: a mode
    /// changed within one step of fx's last look keeps every other field, so the mode itself is part of the key.
    mode: u32 = 0,
};

pub const EntryKind = enum { file, link, other };

/// One path of an item. All strings belong to the observation's arena.
pub const Entry = struct {
    /// The path under the item's root: empty for a single file, `<name>/profile.json`, or a mod link's name.
    rel: []const u8,
    kind: EntryKind,
    /// A file's bytes or a link's target. Empty for `other`.
    bytes: []const u8,
    stat: StatKey,
    /// The permission bits of a control file, also one fx cannot read: a single file (settings, trust, MCP, sandbox) or
    /// an agent profile's file. Who can read, write, and run it is part of what the person accepted. Null for folders,
    /// links, and mod links, and for a record written before fx kept it, which leaves the mode unjudged.
    mode: ?u32 = null,
};

/// One item as fx read it. Owns its memory; free it with deinit.
pub const Observation = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    /// The folder of a tree item, for a cheap check of added and removed entries.
    root_stat: ?StatKey = null,
    /// fx could not read all of it (too big, too many entries, unreadable): never accepted as it is.
    complete: bool = true,

    pub fn deinit(self: *Observation) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn single(self: *const Observation) ?Entry {
        return if (self.entries.len == 1 and self.entries[0].rel.len == 0) self.entries[0] else null;
    }

    /// The bytes of a single regular file, or null when there is none.
    pub fn fileBytes(self: *const Observation) ?[]const u8 {
        const entry = self.single() orelse return null;
        return if (entry.kind == .file) entry.bytes else null;
    }

    /// The mode of a single control file, or null when it has none fx knows.
    pub fn fileMode(self: *const Observation) ?u32 {
        const entry = self.single() orelse return null;
        return entry.mode;
    }
};

pub fn statKey(stat: std.Io.File.Stat) StatKey {
    return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime, .ctime = stat.ctime, .kind = stat.kind, .mode = modeOf(stat.permissions) };
}

/// The stat of `path` without following a link, or null when nothing is there.
pub fn lstat(path: []const u8) ?StatKey {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch return null;
    return statKey(stat);
}

/// Reads `item` at `item_path`. The caller frees the observation.
pub fn read(gpa: std.mem.Allocator, item: items.Item, item_path: []const u8) std.mem.Allocator.Error!Observation {
    return readKnowing(gpa, item, item_path, null, null);
}

/// `read`, but a mod link whose target is the one `known` records keeps the tree digest `known` has for it, so no mod
/// tree is walked: the start's look stays a few stats and small reads (`RULES.md` R2.2). The name of each such link is
/// added to `reused`, in the observation's arena, for the mod's own load to verify (`Guard.mayLoadMod`).
pub fn readKnowing(
    gpa: std.mem.Allocator,
    item: items.Item,
    item_path: []const u8,
    known: ?[]const Entry,
    reused: ?*std.ArrayList([]const u8),
) std.mem.Allocator.Error!Observation {
    var observation: Observation = .{ .arena = .init(gpa) };
    errdefer observation.arena.deinit();
    const arena = observation.arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    switch (items.spec(item).kind) {
        .whole_file, .keys => {
            if (try readEntryWithStat(arena, item_path, "")) |found| {
                var entry = found.entry;
                if (found.stat.kind == .file) entry.mode = modeOf(found.stat.permissions);
                // A file its loader refuses when the group or others can write it holds no bytes fx keeps: its loader
                // reads the disk, and refuses it there (`hooks_host/trust.zig` TrustFileUnsafe).
                if (entry.kind == .file and items.othersMayNotWrite(item) and othersCanWrite(item_path)) entry.kind = .other;
                try entries.append(arena, entry);
            }
        },
        .agents => {
            observation.root_stat = lstat(item_path);
            observation.complete = try readProfiles(arena, item_path, &entries);
        },
        .mods => {
            observation.root_stat = lstat(item_path);
            observation.complete = try readModLinks(arena, item_path, &entries, known, reused);
        },
    }
    for (entries.items) |entry| {
        if (entry.kind == .other and entry.stat.size > items.max_file_bytes) observation.complete = false;
    }
    observation.entries = entries.items;
    return observation;
}

/// The entry at `root/rel`, or null when nothing is there.
fn readEntry(arena: std.mem.Allocator, root: []const u8, rel: []const u8) std.mem.Allocator.Error!?Entry {
    const found = (try readEntryWithStat(arena, root, rel)) orelse return null;
    return found.entry;
}

/// `readEntry`, with the stat it read the entry by.
fn readEntryWithStat(arena: std.mem.Allocator, root: []const u8, rel: []const u8) std.mem.Allocator.Error!?struct { entry: Entry, stat: std.Io.File.Stat } {
    const full = if (rel.len == 0) root else try std.Io.Dir.path.join(arena, &.{ root, rel });
    const stat = io_mod.statFile(std.Io.Dir.cwd(), full, .{ .follow_symlinks = false }) catch return null;
    const key = statKey(stat);
    const rel_copy = try arena.dupe(u8, rel);
    const other: Entry = .{ .rel = rel_copy, .kind = .other, .bytes = "", .stat = key };
    const entry: Entry = switch (key.kind) {
        .file => blk: {
            if (key.size > items.max_file_bytes) break :blk other;
            const bytes = readRegular(arena, full) orelse break :blk other;
            break :blk .{ .rel = rel_copy, .kind = .file, .bytes = bytes, .stat = key };
        },
        .sym_link => blk: {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const target_len = std.Io.Dir.cwd().readLink(io_mod.getIo(), full, &buffer) catch break :blk other;
            break :blk .{ .rel = rel_copy, .kind = .link, .bytes = try arena.dupe(u8, buffer[0..target_len]), .stat = key };
        },
        else => other,
    };
    return .{ .entry = entry, .stat = stat };
}

/// The permission bits fx keeps of a mode: who may read, write, and run the file, and the set-id and sticky bits.
pub fn modeOf(permissions: std.Io.File.Permissions) u32 {
    return @intCast(permissions.toMode() & 0o7777);
}

/// Whether going from mode `before` to `after` is a change the person did not accept: the mode gives someone a bit
/// it did not have (another account may now write or read the file, or run it), or the owner can no longer read it,
/// so fx cannot read what it holds. A mode that only takes other bits away, as the settings store's private write
/// does, is taken as it is.
pub fn modeWidens(before: u32, after: u32) bool {
    const owner_read: u32 = 0o400;
    const lost_owner_read = before & owner_read != 0 and after & owner_read == 0;
    const gained = after & ~before & 0o7777 != 0;
    return lost_owner_read or gained;
}

/// Whether an entry of `now` has a known mode that widens the known mode of its entry in `accepted` (`modeWidens`).
pub fn modeWidened(accepted: []const Entry, now: []const Entry) bool {
    for (now) |entry| {
        const after = entry.mode orelse continue;
        for (accepted) |before| {
            if (!std.mem.eql(u8, before.rel, entry.rel)) continue;
            if (modeWidens(before.mode orelse continue, after)) return true;
        }
    }
    return false;
}

/// Whether the group or others can write the file at `full`, by its own mode; a file fx cannot stat counts as one.
fn othersCanWrite(full: []const u8) bool {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), full, .{ .follow_symlinks = false }) catch return true;
    return io_mod.othersCanWrite(stat.permissions);
}

fn readRegular(arena: std.mem.Allocator, full: []const u8) ?[]const u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), full, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(arena, &file, items.max_file_bytes + 1) catch null;
}

fn readProfiles(arena: std.mem.Allocator, root: []const u8, entries: *std.ArrayList(Entry)) std.mem.Allocator.Error!bool {
    const io = io_mod.getIo();
    const root_entry = (try readEntry(arena, root, "")) orelse return true;
    // The person's agents folder kept elsewhere through a link, as a dotfiles setup does: fx reads the profiles through
    // it, as the profile loader does, so they stay the person's and no repository profile of the same name replaces
    // them. The link is an entry of its own, so a link that points elsewhere now is a change, and fx never puts a
    // change back through it (`rootIsLink`).
    const linked = root_entry.kind == .link;
    if (linked) try entries.append(arena, root_entry);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true, .follow_symlinks = linked }) catch return true;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch return false) |entry| {
        if (names.items.len >= items.max_profiles) return false;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        // The profile's own folder, so a file added inside it moves a stat fx checks.
        if (try readEntry(arena, root, name)) |folder| try entries.append(arena, folder);
        for (items.profile_files) |file_name| {
            const rel = try std.Io.Dir.path.join(arena, &.{ name, file_name });
            const found = (try readEntryWithStat(arena, root, rel)) orelse continue;
            var entry = found.entry;
            if (found.stat.kind == .file) entry.mode = modeOf(found.stat.permissions);
            try entries.append(arena, entry);
        }
    }
    return true;
}

/// Whether a profiles observation was read through a link at the folder itself (`readProfiles`).
pub fn rootIsLink(entries: []const Entry) bool {
    for (entries) |entry| if (entry.rel.len == 0 and entry.kind == .link) return true;
    return false;
}

/// The enabled and disabled mod links (`<name>`, `<name>.off`). The store's own folders, which start with a dot, are
/// fx's bookkeeping and are left out.
fn readModLinks(
    arena: std.mem.Allocator,
    root: []const u8,
    entries: *std.ArrayList(Entry),
    known: ?[]const Entry,
    reused: ?*std.ArrayList([]const u8),
) std.mem.Allocator.Error!bool {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true, .follow_symlinks = false }) catch return true;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch return false) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (names.items.len >= items.max_mod_links) return false;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        var entry = (try readEntry(arena, root, name)) orelse continue;
        if (entry.kind == .link and isStoreTarget(entry.bytes)) {
            if (knownDigest(known, name, entry.bytes)) |bytes| {
                entry.bytes = try arena.dupe(u8, bytes);
                if (reused) |list| try list.append(arena, entry.rel);
            } else {
                entry.bytes = try withTreeDigest(arena, root, entry.bytes);
            }
        }
        try entries.append(arena, entry);
    }
    return true;
}

/// The entry bytes `known` holds for the store link `name` to `target`, when it points to the same target.
fn knownDigest(known: ?[]const Entry, name: []const u8, target: []const u8) ?[]const u8 {
    for (known orelse return null) |entry| {
        if (entry.kind != .link or !std.mem.eql(u8, entry.rel, name)) continue;
        const same_target = entry.bytes.len > target.len and std.mem.startsWith(u8, entry.bytes, target) and entry.bytes[target.len] == '\n';
        return if (same_target) entry.bytes else null;
    }
    return null;
}

/// The mod link `root/name` with its target only, no tree digest: a stat and a `readlink`.
pub fn readModLinkTarget(arena: std.mem.Allocator, root: []const u8, name: []const u8) std.mem.Allocator.Error!?Entry {
    return readEntry(arena, root, name);
}

/// The mod link `root/name`. A link into the store also holds a digest of the tree it points to, after a newline, so a
/// file changed inside the tree changes the entry too (`tests/tla/control_files/ControlGuard.tla` mutant-stop-no-compare).
pub fn readModLink(arena: std.mem.Allocator, root: []const u8, name: []const u8) std.mem.Allocator.Error!?Entry {
    var entry = (try readEntry(arena, root, name)) orelse return null;
    if (entry.kind != .link or !isStoreTarget(entry.bytes)) return entry;
    entry.bytes = try withTreeDigest(arena, root, entry.bytes);
    return entry;
}

fn withTreeDigest(arena: std.mem.Allocator, root: []const u8, target: []const u8) std.mem.Allocator.Error![]const u8 {
    const tree = try std.Io.Dir.path.join(arena, &.{ root, target });
    const digest = (try treeDigest(arena, tree)) orelse return arena.print("{s}\n{s}", .{ target, over_cap_mark });
    return arena.print("{s}\n{s}", .{ target, &std.fmt.bytesToHex(digest, .lower) });
}

/// What a mod link's entry holds in place of a digest when its tree has more than `max_tree_entries` entries: fx
/// cannot check such a tree, so the mod never loads (6.8).
const over_cap_mark = "over-cap";

/// Whether `entry`, a mod link's, points to a tree past the cap.
pub fn overCap(entry: Entry) bool {
    return entry.kind == .link and std.mem.endsWith(u8, entry.bytes, "\n" ++ over_cap_mark);
}

/// Whether the tree the mod link `root/name` points to has more than `max_tree_entries` entries. Counts names only, for
/// a load where no guard runs.
pub fn modTreeOverCap(arena: std.mem.Allocator, root: []const u8, name: []const u8) std.mem.Allocator.Error!bool {
    const entry = (try readEntry(arena, root, name)) orelse return false;
    if (entry.kind != .link or !isStoreTarget(entry.bytes)) return false;
    const io = io_mod.getIo();
    var dir = std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(arena, &.{ root, entry.bytes }), .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var count: usize = 0;
    while (walker.next(io) catch null) |_| {
        count += 1;
        if (count > max_tree_entries) return true;
    }
    return false;
}

fn isStoreTarget(target: []const u8) bool {
    if (!std.mem.startsWith(u8, target, ".store/")) return false;
    var parts = std.mem.splitScalar(u8, target, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// The most entries a tree's digest reads. A tree with more has no digest: it is past the cap (`overCap`).
pub const max_tree_entries: usize = 50_000;

/// A digest of every path under `tree`, in name order, with its kind, inode, size, change and modify times, and a
/// link's target: one `lstat` per entry, no file read (6.8). A write to a file moves its ctime, which no user can set
/// back. A tree fx cannot open has the digest of nothing; one past the cap has none (null).
fn treeDigest(arena: std.mem.Allocator, tree: []const u8) std.mem.Allocator.Error!?[32]u8 {
    const io = io_mod.getIo();
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var dir = std.Io.Dir.cwd().openDir(io, tree, .{ .iterate = true, .follow_symlinks = false }) catch return hasher.finalResult();
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (paths.items.len >= max_tree_entries) return null;
        try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (paths.items) |rel| {
        hasher.update(rel);
        hasher.update("\x00");
        // Relative to the open tree, so no path is joined or walked again from the root.
        const key = statKey(io_mod.statFile(dir, rel, .{ .follow_symlinks = false }) catch continue);
        hasher.update(@tagName(key.kind));
        hasher.update(std.mem.asBytes(&key.inode));
        hasher.update(std.mem.asBytes(&key.size));
        hasher.update(std.mem.asBytes(&key.mtime.nanoseconds));
        hasher.update(std.mem.asBytes(&key.ctime.nanoseconds));
        if (key.kind == .sym_link) {
            const target_len = dir.readLink(io, rel, &buffer) catch continue;
            hasher.update(buffer[0..target_len]);
        }
    }
    return hasher.finalResult();
}

/// Sorts entries by their path, the order `read` gives them in.
pub fn sortEntries(entries: []Entry) void {
    std.mem.sort(Entry, entries, {}, entryLessThan);
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return lessThan({}, a.rel, b.rel);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Whether two observations hold the same entries, kinds and bytes.
pub fn sameContent(a: []const Entry, b: []const Entry) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.rel, right.rel)) return false;
        if (left.kind != right.kind) return false;
        if (!std.mem.eql(u8, left.bytes, right.bytes)) return false;
        // A mode is compared where both sides know it: a record from before fx kept modes leaves it unjudged.
        if (left.mode != null and right.mode != null and left.mode.? != right.mode.?) return false;
    }
    return true;
}

/// Whether nothing at the item's paths moved since `before`, so its content cannot have changed: the cheap check
/// that runs first on every check.
pub fn unchangedSince(item: items.Item, item_path: []const u8, before: *const Observation) bool {
    switch (items.spec(item).kind) {
        .whole_file, .keys => {
            const now = lstat(item_path);
            const entry = before.single();
            if (now == null) return entry == null;
            const accepted = entry orelse return false;
            return std.meta.eql(now.?, accepted.stat);
        },
        .agents, .mods => {
            if (!std.meta.eql(lstat(item_path), before.root_stat)) return false;
            if (items.spec(item).kind == .mods) return true;
            // A profile's files can change without its folder: stat each.
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            for (before.entries) |entry| {
                const full = std.mem.print(&buffer, "{s}/{s}", .{ item_path, entry.rel }) catch return false;
                if (!std.meta.eql(lstat(full), entry.stat)) return false;
            }
            return true;
        },
    }
}
