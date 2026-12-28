//! The old user hooks' approval rule: whether a hook file's hooks run, and the hash of a hook file's
//! hooks. The trust file itself lives in `src/core/folder_trust/folder_trust.zig`.

const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const io_mod = @import("../shared/io.zig");

pub const Hash = folder_trust.Hash;
pub const Source = folder_trust.Source;

/// Who owns a hook file, which decides whether its hooks also need the folder's trust. A file in the workspace is
/// repo content: anyone who can commit to the repo writes it. The person's own files live in their profile and home.
pub const Owner = enum { person, repo };

pub fn ownerOf(layer: hooks.config.Layer) Owner {
    return switch (layer) {
        .project => .repo,
        .profile, .workspace => .person,
    };
}

/// Whether the hooks of one hook file run now: approved and unchanged, never approved (or in a folder the person did
/// not trust), or changed since the person approved them.
pub const FileState = enum { runs, waits_for_trust, changed };

/// Whether the hooks of one hook source run. A repo file's hooks need the folder's trust, and every file's hooks run
/// only while the hash the person approved is the hash of its hooks now. It reads nothing but its arguments, so every
/// check (at load, at each turn's refresh, and right before each hook starts) gives the same answer for the same facts.
pub fn decide(store: *const folder_trust.Store, owner: Owner, folder_trusted: bool, source: Source, hooks_sha256: Hash) FileState {
    if (owner == .repo and !folder_trusted) return .waits_for_trust;
    const approved = store.approvalOf(source) orelse return .waits_for_trust;
    const now = folder_trust.hex(hooks_sha256);
    return if (std.mem.eql(u8, &approved, &now)) .runs else .changed;
}

const Sha256 = std.crypto.hash.sha2.Sha256;

/// The hash of a hook file's hooks of `layer`: the id and the `hook.hash` of each, in file order. `hook.hash` leaves
/// the id out, since a hook with no id takes its id from it, so the id goes in here: `fx hook disable` names a hook by
/// its id, and a renamed hook must not slip past that. Each id is written after its length, so two hooks' ids cannot
/// run together. An edit elsewhere in the file, such as a key fx does not know, leaves the hash as it was, and any added, removed, renamed, or edited hook changes it.
pub fn hooksSha256(file_hooks: []const hooks.config.Hook, layer: hooks.config.Layer) Hash {
    var hasher = Sha256.init(.{});
    for (file_hooks) |*hook| {
        if (hook.layer != layer) continue;
        var id_len: [8]u8 = undefined;
        std.mem.writeInt(u64, &id_len, hook.id.len, .little);
        hasher.update(&id_len);
        hasher.update(hook.id);
        hasher.update(&hook.hash);
    }
    var out: Hash = undefined;
    hasher.final(&out);
    return out;
}

fn testHash(byte: u8) Hash {
    return @splat(byte);
}

test "an old trust file with per-hook entries loads, and a save keeps them for the older fx" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(alloc, &.{ root, folder_trust.trust_file_name });
    defer alloc.free(file_path);

    const digest = std.fmt.bytesToHex(testHash(0x55), .lower);
    const old = try alloc.print(
        "{{\"version\":1,\"trusted\":[{{\"digest\":\"{s}\",\"label\":\"old\"}},{{\"digest\":\"{s}\",\"label\":\"agent hook\",\"identity\":\"profile\",\"by\":\"agent\"}}],\"disabled\":[{{\"workspace\":\"/w\",\"id\":\"lint\"}}]}}",
        .{ digest[0..], digest[0..] },
    );
    defer alloc.free(old);
    try io_mod.writeFileAtomic(alloc, file_path, old);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});

    var loaded = try folder_trust.load(alloc, file_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.legacy.items.len);
    try std.testing.expect(loaded.isDisabled("/w", "lint"));
    // fx decides by folders and approvals only: an old entry trusts nothing.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&loaded, .person, true, .{ .path = "/p/hooks.json" }, testHash(0x55)));

    _ = try loaded.trustFolder(alloc, "/w");
    try folder_trust.save(alloc, file_path, &loaded);
    var again = try folder_trust.load(alloc, file_path);
    defer again.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), again.legacy.items.len);
    try std.testing.expectEqualStrings("old", again.legacy.items[0].label);
    try std.testing.expectEqual(@as(?[]u8, null), again.legacy.items[0].identity);
    try std.testing.expect(again.legacy.items[1].by_agent);
    try std.testing.expect(again.isFolderTrusted("/w"));
    try std.testing.expect(again.isDisabled("/w", "lint"));
}

test "a repo file's hooks run only in a trusted folder, and every file's hooks only while their approved hash holds" {
    const alloc = std.testing.allocator;
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    const repo: Source = .{ .path = "/work/app/.fx/hooks.json" };
    const own: Source = .{ .path = "/home/p/.fx/hooks.json" };

    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, false, repo, testHash(1)));
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, true, repo, testHash(1)));
    _ = try store.approve(alloc, repo, testHash(1));
    // An approval alone does not run a repo file's hooks: the folder must be trusted too.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, false, repo, testHash(1)));
    try std.testing.expectEqual(FileState.runs, decide(&store, .repo, true, repo, testHash(1)));
    try std.testing.expectEqual(FileState.changed, decide(&store, .repo, true, repo, testHash(2)));

    // The person's own file needs no folder trust, only its approval.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .person, false, own, testHash(3)));
    _ = try store.approve(alloc, own, testHash(3));
    try std.testing.expectEqual(FileState.runs, decide(&store, .person, false, own, testHash(3)));
    try std.testing.expectEqual(FileState.changed, decide(&store, .person, false, own, testHash(4)));
    // The hooks the profile file keeps for one workspace are their own source.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .person, false, .{ .path = own.path, .workspace = "/work/app" }, testHash(3)));
}

test "the repo layers need the folder's trust and the person's layers do not" {
    try std.testing.expectEqual(Owner.repo, ownerOf(.project));
    try std.testing.expectEqual(Owner.person, ownerOf(.profile));
    try std.testing.expectEqual(Owner.person, ownerOf(.workspace));
}

test "a hook file's hash follows its hooks of one layer, and not its other settings" {
    const alloc = std.testing.allocator;
    const guard = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    const with_model = "{\"model\":\"a\",\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    const edited = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./other.sh\"}]}]}}";
    const added = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"},{\"type\":\"command\",\"command\":\"true\"}]}]}}";
    const options: hooks.config.ParseOptions = .{ .layer = .project };

    var base = try hooks.config.parse(alloc, guard, options);
    defer base.deinit(alloc);
    var other_setting = try hooks.config.parse(alloc, with_model, options);
    defer other_setting.deinit(alloc);
    var changed = try hooks.config.parse(alloc, edited, options);
    defer changed.deinit(alloc);
    var more = try hooks.config.parse(alloc, added, options);
    defer more.deinit(alloc);

    const hash = hooksSha256(base.hooks, .project);
    try std.testing.expectEqualSlices(u8, &hash, &hooksSha256(other_setting.hooks, .project));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(changed.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(more.hooks, .project)));
    // Hooks of another layer in the same file do not count.
    try std.testing.expectEqualSlices(u8, &hooksSha256(&.{}, .profile), &hooksSha256(base.hooks, .profile));
}

test "a hook file's hash changes when a hook's id is renamed or removed, since fx hook disable names hooks by id" {
    const alloc = std.testing.allocator;
    const named = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"./guard.sh\"}]}]}}";
    const renamed = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard2\",\"command\":\"./guard.sh\"}]}]}}";
    const unnamed = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    // The id moves from one hook to the other: the same set of ids, in a different order.
    const pair = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"a\",\"command\":\"x\"},{\"type\":\"command\",\"id\":\"b\",\"command\":\"y\"}]}]}}";
    const swapped = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"b\",\"command\":\"x\"},{\"type\":\"command\",\"id\":\"a\",\"command\":\"y\"}]}]}}";
    const options: hooks.config.ParseOptions = .{ .layer = .project };

    var base = try hooks.config.parse(alloc, named, options);
    defer base.deinit(alloc);
    var other_id = try hooks.config.parse(alloc, renamed, options);
    defer other_id.deinit(alloc);
    var no_id = try hooks.config.parse(alloc, unnamed, options);
    defer no_id.deinit(alloc);
    var first = try hooks.config.parse(alloc, pair, options);
    defer first.deinit(alloc);
    var second = try hooks.config.parse(alloc, swapped, options);
    defer second.deinit(alloc);

    const hash = hooksSha256(base.hooks, .project);
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(other_id.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(no_id.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hooksSha256(first.hooks, .project), &hooksSha256(second.hooks, .project)));
    // The same file parsed again gives the same hash.
    var again = try hooks.config.parse(alloc, named, options);
    defer again.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &hash, &hooksSha256(again.hooks, .project));
}
