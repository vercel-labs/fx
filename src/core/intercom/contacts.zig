//! The contacts folder, `<fx home>/intercom/`: one record per chat that an
//! fx with Intercom on has open, `<id>.json`, beside a lock file,
//! `<id>.lock` (`tests/tla/intercom/IntercomDiscovery.tla`, design b).
//!
//! The process that offers a chat takes an exclusive `flock` on its lock
//! file and holds it while the chat is open. It writes the record only while
//! it holds the lock, always by an atomic rename, so a reader never sees a
//! half-written record or a gap while a title or state changes
//! (OpenRecordStays). When the chat closes it removes the record, then the
//! lock file, then lets the lock go. A second process cannot take the lock
//! of a chat another one offers (OneOwner).
//!
//! A reader tries each lock shared and without waiting. When it gets the
//! lock, no process holds the record: its process ended without removing
//! it, so the reader removes it (StaleCleaned). When it cannot, a process
//! holds it, and the reader reads the record (NoDeadListed). Since a reader
//! never takes a lock exclusively, two readers never mistake each other for
//! a live process. The kernel frees a lock however its process ends, so a
//! record never outlives its process as a live one.
//!
//! A reader that removes a stale lock file can race a process that opened
//! the same path to take it; that process checks, after it took the lock,
//! that the path still names the file it locked, and tries again if not.

const std = @import("std");
const contact_mod = @import("contact.zig");

const Contact = contact_mod.Contact;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const folder_name = "intercom";
const record_suffix = ".json";
const lock_suffix = ".lock";
const temp_suffix = ".json.tmp";
/// The most files one scan looks at. The folder holds a record and a lock
/// for each chat open in an fx with Intercom on, so this is far more than a
/// person runs; a scan that meets more lists the first it read and says so.
pub const max_scan_files = 4096;
/// How many times `take` opens the lock file again after a reader removed
/// the one it locked. Each retry needs a reader that removed a stale file in
/// the same instant, so a third is never needed in practice.
const max_take_attempts = 3;
const name_buffer_bytes = contact_mod.max_id_bytes + temp_suffix.len;

/// Opens the contacts folder in `home`, the fx home, making it private to
/// the user when it is new. The caller closes it.
pub fn openFolder(io: Io, home: Io.Dir) !Io.Dir {
    return home.createDirPathOpen(io, folder_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
}

/// The name of this computer, as records name it, in `buf`.
pub fn hostName(buf: *[contact_mod.max_host_bytes]u8) []const u8 {
    var system: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = std.posix.gethostname(&system) catch "unknown";
    const len = @min(name.len, buf.len);
    @memcpy(buf[0..len], name[0..len]);
    return buf[0..len];
}

pub const TakeError = error{ Busy, InvalidId } || Io.File.OpenError || Io.File.LockError || Io.File.StatError || Io.Dir.StatFileError;
pub const WriteError = error{ IdMismatch, Invalid } || Io.File.OpenError || Io.File.Writer.Error || Io.Dir.RenameError || Allocator.Error;

/// The lock and record of one chat this process offers. Owned by whoever
/// took it; `withdraw` frees it.
pub const Offer = struct {
    lock: Io.File,
    id_buf: [contact_mod.max_id_bytes]u8,
    id_len: usize,
    /// The record it last wrote, so an unchanged chat writes nothing.
    written: std.ArrayList(u8) = .empty,

    pub fn chatId(self: *const Offer) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    /// Takes the lock of chat `id` in `dir`. `Busy` when another process
    /// offers the chat, or a reader is removing its stale record right now;
    /// the caller tries again on a later pass.
    pub fn take(io: Io, dir: Io.Dir, id: []const u8) TakeError!Offer {
        if (!contact_mod.validId(id)) return error.InvalidId;
        var name_buf: [name_buffer_bytes]u8 = undefined;
        const lock_name = fileName(&name_buf, id, lock_suffix);
        var attempt: usize = 0;
        while (attempt < max_take_attempts) : (attempt += 1) {
            const file = try dir.createFile(io, lock_name, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) });
            if (!(try lockOrClose(io, file))) return error.Busy;
            // A reader that found the file stale may have removed it between
            // the create and the lock; the lock is then on a file no one else
            // can find, so take the one at the path.
            if (try stillAt(io, dir, file, lock_name)) {
                var offer: Offer = .{ .lock = file, .id_buf = undefined, .id_len = id.len };
                @memcpy(offer.id_buf[0..id.len], id);
                return offer;
            }
            file.close(io);
        }
        return error.Busy;
    }

    /// Writes `contact` as the chat's record unless it is the record this
    /// offer last wrote. The rename replaces the old record at once. On an
    /// error the old record stays, and the next call writes again.
    pub fn write(self: *Offer, alloc: Allocator, io: Io, dir: Io.Dir, contact: Contact) WriteError!void {
        if (!std.mem.eql(u8, contact.id, self.chatId())) return error.IdMismatch;
        var record: Io.Writer.Allocating = .init(alloc);
        defer record.deinit();
        contact_mod.encode(contact, &record.writer) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            error.Invalid => error.Invalid,
        };
        if (std.mem.eql(u8, record.written(), self.written.items)) return;
        var temp_buf: [name_buffer_bytes]u8 = undefined;
        var record_buf: [name_buffer_bytes]u8 = undefined;
        const temp_name = fileName(&temp_buf, self.chatId(), temp_suffix);
        const record_name = fileName(&record_buf, self.chatId(), record_suffix);
        {
            const temp = try dir.createFile(io, temp_name, .{ .permissions = .fromMode(0o600) });
            defer temp.close(io);
            try temp.writeStreamingAll(io, record.written());
        }
        try dir.rename(temp_name, dir, record_name, io);
        self.written.clearRetainingCapacity();
        try self.written.appendSlice(alloc, record.written());
    }

    /// Removes the record and the lock file, then lets the lock go. A file
    /// it cannot remove is left for a reader, which finds it stale.
    pub fn withdraw(self: *Offer, alloc: Allocator, io: Io, dir: Io.Dir) void {
        removeFiles(io, dir, self.chatId());
        self.lock.close(io);
        self.written.deinit(alloc);
        self.* = undefined;
    }
};

/// What one scan found. Everything is in `arena`; `deinit` frees it.
pub const Scan = struct {
    arena: std.heap.ArenaAllocator,
    /// The chats a running fx offers: of this computer, in this format, and
    /// not the scanner's own. In the folder's order.
    found: []const Contact = &.{},
    /// Chats whose record this scan could not read, such as on a permission
    /// error. They may still be open.
    unreadable: []const []const u8 = &.{},
    /// Chats whose record was stale, as its process ended without removing
    /// it, and that this scan removed.
    stale: []const []const u8 = &.{},
    /// Records of another computer or format, or that are not records.
    skipped: usize = 0,
    /// Whether the folder held more than `max_scan_files` files.
    truncated: bool = false,

    pub fn deinit(self: *Scan) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ScanOptions = struct {
    /// The scanner's own chat, which it never lists.
    self_id: ?[]const u8 = null,
    /// This computer's name; records of another are skipped.
    host: []const u8,
};

/// Reads the contacts folder `dir` once. Never waits on a lock. Removes
/// the stale records it finds, and lock files no record goes with whose
/// process ended.
pub fn scan(alloc: Allocator, io: Io, dir: Io.Dir, options: ScanOptions) (Allocator.Error || Io.Dir.Iterator.Error)!Scan {
    var result: Scan = .{ .arena = .init(alloc) };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();
    var records: std.ArrayList([]const u8) = .empty;
    var locks: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |entry| {
        if (files == max_scan_files) {
            result.truncated = true;
            break;
        }
        files += 1;
        if (idOf(entry.name, record_suffix)) |id| try records.append(arena, try arena.dupe(u8, id));
        if (idOf(entry.name, lock_suffix)) |id| try locks.append(arena, try arena.dupe(u8, id));
    }
    var found: std.ArrayList(Contact) = .empty;
    var unreadable: std.ArrayList([]const u8) = .empty;
    var stale: std.ArrayList([]const u8) = .empty;
    for (records.items) |id| {
        switch (try readOne(arena, io, dir, id, options)) {
            .found => |contact| try found.append(arena, contact),
            .unreadable => try unreadable.append(arena, id),
            .stale => try stale.append(arena, id),
            .skipped => result.skipped += 1,
            .gone, .own => {},
        }
    }
    // A lock file with no record: its process took the lock and had not
    // written yet, or ended in between. Only the second leaves it free.
    for (locks.items) |id| {
        if (contains(records.items, id)) continue;
        removeIfFree(io, dir, id);
    }
    result.found = found.items;
    result.unreadable = unreadable.items;
    result.stale = stale.items;
    return result;
}

const Read = union(enum) { found: Contact, unreadable, stale, skipped, gone, own };

fn readOne(arena: Allocator, io: Io, dir: Io.Dir, id: []const u8, options: ScanOptions) Allocator.Error!Read {
    var name_buf: [name_buffer_bytes]u8 = undefined;
    const lock = dir.openFile(io, fileName(&name_buf, id, lock_suffix), .{ .allow_directory = false }) catch |err| return switch (err) {
        // A record with no lock file has no process that can hold it, and
        // no process can be writing it: every process takes the lock first.
        error.FileNotFound => .skipped,
        else => .unreadable,
    };
    defer lock.close(io);
    const free = lock.tryLock(io, .shared) catch return .unreadable;
    if (free) {
        removeFiles(io, dir, id);
        return .stale;
    }
    const bytes = dir.readFileAlloc(io, fileName(&name_buf, id, record_suffix), arena, .limited(contact_mod.max_record_bytes + 1)) catch |err| return switch (err) {
        // Its process removed it after this scan listed the folder.
        error.FileNotFound => .gone,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .skipped,
        else => .unreadable,
    };
    const contact = contact_mod.decode(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid, error.Incompatible => .skipped,
    };
    if (!std.mem.eql(u8, contact.id, id)) return .skipped;
    if (!std.mem.eql(u8, contact.host, options.host)) return .skipped;
    if (options.self_id) |own| if (std.mem.eql(u8, own, id)) return .own;
    return .{ .found = contact };
}

/// Removes chat `id`'s record, a temporary file a write left, and its lock
/// file. A file already gone is fine; any other failure leaves the file for
/// the next reader.
fn removeFiles(io: Io, dir: Io.Dir, id: []const u8) void {
    var name_buf: [name_buffer_bytes]u8 = undefined;
    inline for (.{ record_suffix, temp_suffix, lock_suffix }) |suffix| {
        // A file another reader removed first, or one fx can't remove now,
        // stays for the next scan, which finds it stale again.
        dir.deleteFile(io, fileName(&name_buf, id, suffix)) catch {};
    }
}

fn removeIfFree(io: Io, dir: Io.Dir, id: []const u8) void {
    var name_buf: [name_buffer_bytes]u8 = undefined;
    const name = fileName(&name_buf, id, lock_suffix);
    const lock = dir.openFile(io, name, .{ .allow_directory = false }) catch return;
    defer lock.close(io);
    // A lock a process holds, or one fx can't try, stays as it is.
    if (!(lock.tryLock(io, .shared) catch false)) return;
    // Another reader may have removed it first; one fx can't remove now
    // stays for the next scan, which finds it free again.
    dir.deleteFile(io, name) catch {};
}

fn lockOrClose(io: Io, file: Io.File) Io.File.LockError!bool {
    const locked = file.tryLock(io, .exclusive) catch |err| {
        file.close(io);
        return err;
    };
    if (!locked) file.close(io);
    return locked;
}

/// Whether `name` in `dir` is still the file `file` has open.
fn stillAt(io: Io, dir: Io.Dir, file: Io.File, name: []const u8) !bool {
    const held = file.stat(io) catch |err| {
        file.close(io);
        return err;
    };
    const at_path = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {
            file.close(io);
            return err;
        },
    };
    return held.inode == at_path.inode;
}

fn fileName(buf: *[name_buffer_bytes]u8, id: []const u8, comptime suffix: []const u8) []const u8 {
    @memcpy(buf[0..id.len], id);
    @memcpy(buf[id.len..][0..suffix.len], suffix);
    return buf[0 .. id.len + suffix.len];
}

/// The chat id a file name holds with `suffix`, or null when it holds none.
fn idOf(name: []const u8, comptime suffix: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const id = name[0 .. name.len - suffix.len];
    // `<id>.json.tmp` ends in neither suffix, so only finished files count.
    return if (contact_mod.validId(id)) id else null;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

const testing = std.testing;

fn sample(id: []const u8) Contact {
    return .{
        .id = id,
        .title = "",
        .folder = "/Users/example/shop",
        .mode = "ask",
        .state = .idle,
        .activity_ms = 1,
        .pid = 4242,
        .started_ms = 7,
        .host = "studio",
    };
}

fn scanOf(dir: Io.Dir, self_id: ?[]const u8) !Scan {
    return scan(testing.allocator, testing.io, dir, .{ .self_id = self_id, .host = "studio" });
}

fn exists(dir: Io.Dir, name: []const u8) bool {
    _ = dir.statFile(testing.io, name, .{}) catch return false;
    return true;
}

fn writeFile(dir: Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(testing.io, name, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, bytes);
}

// A lock file description held by this test stands for another process: an
// flock conflicts between open file descriptions, also in one process.

test "a chat offered before its first turn is found by its id, and found again after a rename" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var offer = try Offer.take(testing.io, tmp.dir, "fresh1");
    defer offer.withdraw(testing.allocator, testing.io, tmp.dir);
    try offer.write(testing.allocator, testing.io, tmp.dir, sample("fresh1"));
    {
        var result = try scanOf(tmp.dir, "reader");
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.found.len);
        try testing.expectEqualDeep(sample("fresh1"), result.found[0]);
    }
    var renamed = sample("fresh1");
    renamed.title = "backend";
    renamed.state = .working;
    try offer.write(testing.allocator, testing.io, tmp.dir, renamed);
    var result = try scanOf(tmp.dir, "reader");
    defer result.deinit();
    try testing.expectEqualDeep(renamed, result.found[0]);
}

test "a rewrite replaces the record by a rename, and an unchanged chat writes nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var offer = try Offer.take(testing.io, tmp.dir, "c1");
    defer offer.withdraw(testing.allocator, testing.io, tmp.dir);
    try offer.write(testing.allocator, testing.io, tmp.dir, sample("c1"));
    const first = try tmp.dir.statFile(testing.io, "c1.json", .{});
    try offer.write(testing.allocator, testing.io, tmp.dir, sample("c1"));
    try testing.expectEqual(first.inode, (try tmp.dir.statFile(testing.io, "c1.json", .{})).inode);
    var changed = sample("c1");
    changed.title = "t";
    try offer.write(testing.allocator, testing.io, tmp.dir, changed);
    try testing.expect(first.inode != (try tmp.dir.statFile(testing.io, "c1.json", .{})).inode);
    try testing.expect(!exists(tmp.dir, "c1.json.tmp"));
    try testing.expectError(error.IdMismatch, offer.write(testing.allocator, testing.io, tmp.dir, sample("c2")));
    var bad = sample("c1");
    bad.title = "\x1b[31m";
    try testing.expectError(error.Invalid, offer.write(testing.allocator, testing.io, tmp.dir, bad));
}

test "a second process cannot offer a chat another one offers until it withdraws" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var first = try Offer.take(testing.io, tmp.dir, "c1");
    try first.write(testing.allocator, testing.io, tmp.dir, sample("c1"));
    try testing.expectError(error.Busy, Offer.take(testing.io, tmp.dir, "c1"));
    first.withdraw(testing.allocator, testing.io, tmp.dir);
    try testing.expect(!exists(tmp.dir, "c1.json"));
    try testing.expect(!exists(tmp.dir, "c1.lock"));
    var second = try Offer.take(testing.io, tmp.dir, "c1");
    second.withdraw(testing.allocator, testing.io, tmp.dir);
    try testing.expectError(error.InvalidId, Offer.take(testing.io, tmp.dir, "../c1"));
}

test "a withdrawn chat is no longer found, and the reader's own chat never is" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var own = try Offer.take(testing.io, tmp.dir, "own");
    defer own.withdraw(testing.allocator, testing.io, tmp.dir);
    try own.write(testing.allocator, testing.io, tmp.dir, sample("own"));
    var other = try Offer.take(testing.io, tmp.dir, "other");
    try other.write(testing.allocator, testing.io, tmp.dir, sample("other"));
    {
        var result = try scanOf(tmp.dir, "own");
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.found.len);
        try testing.expectEqualStrings("other", result.found[0].id);
    }
    other.withdraw(testing.allocator, testing.io, tmp.dir);
    var result = try scanOf(tmp.dir, "own");
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.found.len);
    try testing.expectEqual(@as(usize, 0), result.stale.len);
}

test "the record of a process that ended without withdrawing is stale, and the scan removes it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var offer = try Offer.take(testing.io, tmp.dir, "crashed");
    try offer.write(testing.allocator, testing.io, tmp.dir, sample("crashed"));
    // kill -9: the kernel lets the lock go, and the files stay.
    offer.lock.close(testing.io);
    offer.written.deinit(testing.allocator);
    try writeFile(tmp.dir, "crashed.json.tmp", "partial");
    var result = try scanOf(tmp.dir, null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.found.len);
    try testing.expectEqual(@as(usize, 1), result.stale.len);
    try testing.expectEqualStrings("crashed", result.stale[0]);
    for ([_][]const u8{ "crashed.json", "crashed.lock", "crashed.json.tmp" }) |name| try testing.expect(!exists(tmp.dir, name));
    // The chat can be offered again, by the process that resumes it.
    var again = try Offer.take(testing.io, tmp.dir, "crashed");
    again.withdraw(testing.allocator, testing.io, tmp.dir);
}

test "records of another computer or format, and files that are no record, are skipped and kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var elsewhere = try Offer.take(testing.io, tmp.dir, "elsewhere");
    defer elsewhere.withdraw(testing.allocator, testing.io, tmp.dir);
    var other_host = sample("elsewhere");
    other_host.host = "laptop";
    try elsewhere.write(testing.allocator, testing.io, tmp.dir, other_host);
    var newer = try Offer.take(testing.io, tmp.dir, "newer");
    defer newer.withdraw(testing.allocator, testing.io, tmp.dir);
    try writeFile(tmp.dir, "newer.json", "{\"version\":2,\"id\":\"newer\"}");
    var garbage = try Offer.take(testing.io, tmp.dir, "garbage");
    defer garbage.withdraw(testing.allocator, testing.io, tmp.dir);
    try writeFile(tmp.dir, "garbage.json", "{\"version\":1,");
    var mismatch = try Offer.take(testing.io, tmp.dir, "mismatch");
    defer mismatch.withdraw(testing.allocator, testing.io, tmp.dir);
    // A record that names another chat than its file.
    var someone: Io.Writer.Allocating = .init(testing.allocator);
    defer someone.deinit();
    try contact_mod.encode(sample("someone"), &someone.writer);
    try writeFile(tmp.dir, "mismatch.json", someone.written());
    // No lock file: no process can hold it.
    try writeFile(tmp.dir, "orphan.json", "{}");
    try writeFile(tmp.dir, "README", "not a record");
    var result = try scanOf(tmp.dir, null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.found.len);
    try testing.expectEqual(@as(usize, 5), result.skipped);
    try testing.expect(exists(tmp.dir, "newer.json"));
    try testing.expect(exists(tmp.dir, "orphan.json"));
    try testing.expect(exists(tmp.dir, "README"));
}

test "a lock file with no record is removed once its process ended, and kept while one holds it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held = try Offer.take(testing.io, tmp.dir, "starting");
    defer held.withdraw(testing.allocator, testing.io, tmp.dir);
    try writeFile(tmp.dir, "left.lock", "");
    var result = try scanOf(tmp.dir, null);
    defer result.deinit();
    try testing.expect(exists(tmp.dir, "starting.lock"));
    try testing.expect(!exists(tmp.dir, "left.lock"));
    try testing.expectEqual(@as(usize, 0), result.found.len);
}

test "a record the scan cannot read is unreadable, not stale, and stays" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var offer = try Offer.take(testing.io, tmp.dir, "locked");
    try offer.write(testing.allocator, testing.io, tmp.dir, sample("locked"));
    // A folder where the lock file belongs: the scan cannot open it as a
    // file, as on a permission error, while the process still holds its lock.
    try tmp.dir.rename("locked.lock", tmp.dir, "locked.lock.aside", testing.io);
    try tmp.dir.createDir(testing.io, "locked.lock", .default_dir);
    {
        var result = try scanOf(tmp.dir, null);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.found.len);
        try testing.expectEqual(@as(usize, 0), result.stale.len);
        try testing.expectEqual(@as(usize, 1), result.unreadable.len);
        try testing.expectEqualStrings("locked", result.unreadable[0]);
        try testing.expect(exists(tmp.dir, "locked.json"));
    }
    try tmp.dir.deleteDir(testing.io, "locked.lock");
    try tmp.dir.rename("locked.lock.aside", tmp.dir, "locked.lock", testing.io);
    var result = try scanOf(tmp.dir, null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 1), result.found.len);
    offer.withdraw(testing.allocator, testing.io, tmp.dir);
}

test "a take checks that the lock it holds is still the file at the path" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "c.lock", .{ .read = true });
    defer file.close(testing.io);
    try testing.expect(try stillAt(testing.io, tmp.dir, file, "c.lock"));
    try tmp.dir.deleteFile(testing.io, "c.lock");
    try testing.expect(!try stillAt(testing.io, tmp.dir, file, "c.lock"));
    try writeFile(tmp.dir, "c.lock", "");
    try testing.expect(!try stillAt(testing.io, tmp.dir, file, "c.lock"));
}

test "openFolder makes the contacts folder private to the user" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try openFolder(testing.io, tmp.dir);
    defer dir.close(testing.io);
    const stat = try tmp.dir.statFile(testing.io, folder_name, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), @backingInt(stat.permissions) & 0o777);
}
