//! The copy of a model catalog that fx keeps on disk, so a launch lists the
//! models it fetched last time while its own fetch is still out. One file for
//! each place a catalog is read from and each access to it:
//! `<fx folder>/model-catalog/<sha256>.json`, private to the user.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_decode = @import("../shared/json_decode.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const model_catalog = @import("../gateway/model_catalog.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Entry = model_catalog.ModelCatalogEntry;

/// AI Gateway's catalog is about 45 KB; a larger copy is neither read nor written.
pub const max_file_bytes: usize = 4 * 1024 * 1024;
const max_entries: usize = 10_000;
const max_text_bytes: usize = 1024;
const format_version: u32 = 1;
/// Copies older than this are never served (`read` returns null).
pub const default_ttl_ms: i64 = 24 * std.time.ms_per_hour;
/// Copies whose `mtime` is further ahead of the wall clock than this are ignored.
const max_future_skew_ms: i64 = 60_000;
/// Maximum `.json` catalog copies retained in `<fx folder>/model-catalog/` (RULES.md D8).
const max_cached_catalogs: usize = 64;

pub const ReadError = error{InvalidCopy};
pub const WriteError = error{NotStorable};

const StoredEntry = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    model_type: []const u8,
    released: i64 = 0,
    has_tool_use: bool = false,
    refuses_tools: bool = false,
    has_reasoning: bool = false,
    reasoning_efforts: []const []const u8 = &.{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    has_vision: bool = false,
    has_file_input: bool = false,
    has_web_search: bool = false,
    has_explicit_caching: bool = false,
    has_implicit_caching: bool = false,
    context_window: u32 = 0,
    max_tokens: u32 = 0,
    web_search_price: ?[]const u8 = null,
    fast_variant_of: ?[]const u8 = null,
    token_pass: bool = false,
};

const StoredFile = struct {
    version: u32,
    models: []const StoredEntry,
};

const file_extension = ".json";

/// The name of a copy file inside `<fx folder>/model-catalog/`.
pub const FileName = [Sha256.digest_length * 2 + file_extension.len]u8;

/// The name of the file that holds the copy of the catalog read from `scope`
/// with `access`: `<sha256>.json`. The digest covers the scope and the access,
/// so a copy is never read for another place, team, account, credential, or
/// kind of access.
pub fn fileName(scope: []const u8, access: model_catalog.AccessMetadata) FileName {
    const hex = std.fmt.bytesToHex(scopeDigest(scope, access), .lower);
    return (hex ++ file_extension.*);
}

fn scopeDigest(scope: []const u8, access: model_catalog.AccessMetadata) [Sha256.digest_length]u8 {
    var digest = Sha256.init(.{});
    digest.update(scope);
    digest.update(&.{0});
    digest.update(@tagName(access.level));
    digest.update(&.{0});
    digest.update(if (access.source) |source| @tagName(source) else "");
    digest.update(&.{0});
    digest.update(if (access.public_only_reason) |reason| @tagName(reason) else "");
    digest.update(&.{0});
    digest.update(&access.scope_digest);
    var sum: [Sha256.digest_length]u8 = undefined;
    digest.final(&sum);
    return sum;
}

/// Writes `entries` as a copy. An entry with an alternate id comes from an
/// adapter's own table, which a copy cannot point at, so such a catalog is
/// not stored.
fn encode(alloc: Allocator, writer: *std.Io.Writer, entries: []const Entry) (Allocator.Error || WriteError || std.Io.Writer.Error)!void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (entries.len > max_entries) return error.NotStorable;
    const stored = try arena.alloc(StoredEntry, entries.len);
    for (entries, stored) |*entry, *out| {
        if (entry.alternate_id != null) return error.NotStorable;
        const efforts = try arena.alloc([]const u8, entry.reasoning_efforts.items.len);
        for (entry.reasoning_efforts.items, efforts) |*effort, *label| label.* = effort.label();
        out.* = .{
            .id = entry.id,
            .name = entry.name,
            .model_type = entry.model_type,
            .released = entry.released,
            .has_tool_use = entry.has_tool_use,
            .refuses_tools = entry.refuses_tools,
            .has_reasoning = entry.has_reasoning,
            .reasoning_efforts = efforts,
            .supports_fast_mode = entry.supports_fast_mode,
            .supports_ultrafast_mode = entry.supports_ultrafast_mode,
            .has_vision = entry.has_vision,
            .has_file_input = entry.has_file_input,
            .has_web_search = entry.has_web_search,
            .has_explicit_caching = entry.has_explicit_caching,
            .has_implicit_caching = entry.has_implicit_caching,
            .context_window = entry.context_window,
            .max_tokens = entry.max_tokens,
            .web_search_price = entry.web_search_price,
            .fast_variant_of = entry.fast_variant_of,
            .token_pass = entry.token_pass,
        };
    }
    try std.json.Stringify.value(StoredFile{ .version = format_version, .models = stored }, .{}, writer);
}

/// Reads a copy that `encode` wrote. The caller owns the entries and frees
/// them with `model_catalog.freeModelCatalog`. Bytes that are not such a copy,
/// such as another version, a cut file, or text that is not safe to show, are
/// refused whole.
pub fn decode(alloc: Allocator, bytes: []const u8) (Allocator.Error || ReadError)!std.ArrayList(Entry) {
    if (bytes.len > max_file_bytes) return error.InvalidCopy;
    var parsed = json_decode.text_only.parseFromSlice(StoredFile, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCopy,
    };
    defer parsed.deinit();
    const file = parsed.value;
    if (file.version != format_version or file.models.len > max_entries) return error.InvalidCopy;

    var entries: std.ArrayList(Entry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.ensureTotalCapacity(alloc, file.models.len);
    for (file.models) |stored| entries.appendAssumeCapacity(try ownedEntry(alloc, stored));
    return entries;
}

fn ownedEntry(alloc: Allocator, stored: StoredEntry) (Allocator.Error || ReadError)!Entry {
    try checkText(stored.id, .required);
    try checkText(stored.model_type, .required);
    if (stored.name) |name| try checkText(name, .optional);
    if (stored.web_search_price) |price| try checkText(price, .optional);
    if (stored.fast_variant_of) |base| try checkText(base, .required);
    if (stored.reasoning_efforts.len > types.ReasoningEffort.max_options) return error.InvalidCopy;

    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(alloc);
    try efforts.ensureTotalCapacity(alloc, stored.reasoning_efforts.len);
    for (stored.reasoning_efforts) |label| {
        efforts.appendAssumeCapacity(types.ReasoningEffort.parse(label) orelse return error.InvalidCopy);
    }
    const id = try alloc.dupe(u8, stored.id);
    errdefer alloc.free(id);
    const model_type = try alloc.dupe(u8, stored.model_type);
    errdefer alloc.free(model_type);
    const name = try dupeOptional(alloc, stored.name);
    errdefer if (name) |value| alloc.free(value);
    const web_search_price = try dupeOptional(alloc, stored.web_search_price);
    errdefer if (web_search_price) |value| alloc.free(value);
    const fast_variant_of = try dupeOptional(alloc, stored.fast_variant_of);
    return .{
        .id = id,
        .name = name,
        .model_type = model_type,
        .released = stored.released,
        .has_tool_use = stored.has_tool_use,
        .refuses_tools = stored.refuses_tools,
        .has_reasoning = stored.has_reasoning,
        .reasoning_efforts = efforts,
        .supports_fast_mode = stored.supports_fast_mode,
        .supports_ultrafast_mode = stored.supports_ultrafast_mode,
        .has_vision = stored.has_vision,
        .has_file_input = stored.has_file_input,
        .has_web_search = stored.has_web_search,
        .has_explicit_caching = stored.has_explicit_caching,
        .has_implicit_caching = stored.has_implicit_caching,
        .context_window = stored.context_window,
        .max_tokens = stored.max_tokens,
        .web_search_price = web_search_price,
        .fast_variant_of = fast_variant_of,
        .token_pass = stored.token_pass,
    };
}

const TextRule = enum { required, optional };

/// Catalog text reaches the model picker, so a copy holds only text the
/// screen can show as it is (`RULES.md` S8).
fn checkText(text: []const u8, rule: TextRule) ReadError!void {
    if (rule == .required and text.len == 0) return error.InvalidCopy;
    if (text.len > max_text_bytes or !text_utils.isTerminalSafe(text)) return error.InvalidCopy;
}

fn dupeOptional(alloc: Allocator, value: ?[]const u8) Allocator.Error!?[]u8 {
    const text = value orelse return null;
    return try alloc.dupe(u8, text);
}

/// The copy named `name` in `<fx folder>/model-catalog/` under `home`, where
/// the fx folder is `$FX_HOME` when set and `<home>/.fx` otherwise, or null
/// when there is none. It follows no symlink below `home`, and never waits on
/// a FIFO or other special file. A file that is not a private regular file of
/// this user's in a private folder, or that is too large or not a copy, is
/// refused. The caller owns the entries.
pub fn read(alloc: Allocator, home: []const u8, name: []const u8) !?std.ArrayList(Entry) {
    const io = io_mod.getIo();
    var home_dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(io, profile_paths.rootParent(home), .{}) };
    defer home_dir.close();
    var fx_dir = (try io_mod.openRealDirIfPresent(&home_dir, profile_paths.rootName())) orelse return null;
    defer fx_dir.close();
    var copies = (try io_mod.openVerifiedPrivateDirIfPresent(&fx_dir, profile_paths.model_catalog_dir_name)) orelse return null;
    defer copies.close();
    var file = io_mod.openExistingReadOnlyRegularFile(copies.dir, name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size > max_file_bytes) return error.InvalidCopy;
    if (!isFresh(stat.mtime.nanoseconds, std.Io.Clock.real.now(io).nanoseconds)) return null;
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_file_bytes);
    defer alloc.free(bytes);
    return try decode(alloc, bytes);
}

fn isFresh(mtime_ns: i96, now_ns: i96) bool {
    const max_age_ns: i96 = @as(i96, default_ttl_ms) * std.time.ns_per_ms;
    const max_skew_ns: i96 = @as(i96, max_future_skew_ms) * std.time.ns_per_ms;
    if (mtime_ns > now_ns) return (mtime_ns -| now_ns) <= max_skew_ns;
    return (now_ns -| mtime_ns) <= max_age_ns;
}

/// `entries` as the bytes of a copy, owned by the caller, or
/// `error.NotStorable` when they cannot be one or would be too large.
pub fn encodeAlloc(alloc: Allocator, entries: []const Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try encode(alloc, &out.writer, entries);
    if (out.written().len > max_file_bytes) return error.NotStorable;
    return out.toOwnedSlice();
}

/// Replaces the copy named `name` under `home` with `bytes` that
/// `encodeAlloc` returned. The fx folder and its copy folder are made
/// private, and neither is followed through a symlink. It renames a synced
/// file into place, so a crash leaves the old copy or the new one, never part
/// of one (`RULES.md` H1).
pub fn writeBytes(alloc: Allocator, home: []const u8, name: []const u8, bytes: []const u8) !void {
    const io = io_mod.getIo();
    // `.iterate` matters on Linux: without it the descriptor is O_PATH and
    // the fsync of a folder this creates fails with EBADF.
    var home_dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(io, profile_paths.rootParent(home), .{ .iterate = true }) };
    defer home_dir.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer fx_dir.close();
    var copies = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.model_catalog_dir_name);
    defer copies.close();
    if (try refreshIfUnchanged(alloc, io, copies.dir, name, bytes)) return;
    try io_mod.durableReplaceVerified(alloc, &copies, name, bytes);
    pruneExcessCatalogs(alloc, io, copies.dir, name);
}

fn refreshIfUnchanged(alloc: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) Allocator.Error!bool {
    var existing = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch return false;
    defer existing.close(io);
    const stat = existing.stat(io) catch return false;
    if (stat.kind != .file or stat.nlink != 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size != bytes.len) return false;
    const current = io_mod.readFileToEnd(alloc, &existing, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer alloc.free(current);
    if (!std.mem.eql(u8, current, bytes)) return false;
    // Best-effort mtime refresh on the verified open file; if updating fails,
    // the identical copy stays intact and is rewritten once its TTL expires.
    existing.setTimestamps(io, .{ .modify_timestamp = .{ .new = std.Io.Clock.real.now(io) } }) catch {};
    return true;
}

const CachedFile = struct {
    name: []u8,
    mtime_ns: i96,

    fn lessThan(_: void, a: CachedFile, b: CachedFile) bool {
        if (a.mtime_ns != b.mtime_ns) return a.mtime_ns < b.mtime_ns;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

fn pruneExcessCatalogs(alloc: Allocator, io: std.Io, dir: std.Io.Dir, keep_name: []const u8) void {
    var files: std.ArrayList(CachedFile) = .empty;
    defer {
        for (files.items) |item| alloc.free(item.name);
        files.deinit(alloc);
    }
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".") or !std.mem.endsWith(u8, entry.name, file_extension)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file) continue;
        const owned_name = alloc.dupe(u8, entry.name) catch return;
        files.append(alloc, .{ .name = owned_name, .mtime_ns = stat.mtime.nanoseconds }) catch {
            alloc.free(owned_name);
            return;
        };
    }
    if (files.items.len <= max_cached_catalogs) return;
    sort_utils.sort(CachedFile, files.items, {}, CachedFile.lessThan);
    const excess = files.items.len - max_cached_catalogs;
    var removed: usize = 0;
    for (files.items) |item| {
        if (removed >= excess) break;
        if (std.mem.eql(u8, item.name, keep_name)) continue;
        dir.deleteFile(io, item.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => continue,
        };
        removed += 1;
    }
}

const testing = std.testing;
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

fn testEntry(alloc: Allocator, id: []const u8) !Entry {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    const model_type = try alloc.dupe(u8, "language");
    return .{ .id = owned_id, .model_type = model_type };
}

fn fullCatalog(alloc: Allocator) !std.ArrayList(Entry) {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.append(alloc, try testEntry(alloc, "lab/model-a"));
    var rich = try testEntry(alloc, "lab/model-b");
    errdefer model_catalog.freeModelCatalogEntry(alloc, rich);
    rich.name = try alloc.dupe(u8, "Model B");
    rich.web_search_price = try alloc.dupe(u8, "0.01");
    rich.fast_variant_of = try alloc.dupe(u8, "lab/model-b-base");
    try rich.reasoning_efforts.append(alloc, .auto);
    try rich.reasoning_efforts.append(alloc, types.ReasoningEffort.literal("high"));
    rich.released = 1_765_000_000;
    rich.has_tool_use = true;
    rich.refuses_tools = true;
    rich.has_reasoning = true;
    rich.supports_fast_mode = true;
    rich.supports_ultrafast_mode = true;
    rich.has_vision = true;
    rich.has_file_input = true;
    rich.has_web_search = true;
    rich.has_explicit_caching = true;
    rich.has_implicit_caching = true;
    rich.context_window = 1_000_000;
    rich.max_tokens = 128_000;
    rich.token_pass = true;
    try entries.append(alloc, rich);
    return entries;
}

fn expectSameCatalog(want: []const Entry, got: []const Entry) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| {
        try testing.expectEqualStrings(a.id, b.id);
        try testing.expectEqualStrings(a.model_type, b.model_type);
        try testing.expectEqualDeep(a.name, b.name);
        try testing.expectEqualDeep(a.web_search_price, b.web_search_price);
        try testing.expectEqualDeep(a.fast_variant_of, b.fast_variant_of);
        try testing.expectEqual(a.reasoning_efforts.items.len, b.reasoning_efforts.items.len);
        for (a.reasoning_efforts.items, b.reasoning_efforts.items) |x, y| try testing.expect(x.eql(y));
        try testing.expectEqual(a.released, b.released);
        try testing.expectEqual(a.has_tool_use, b.has_tool_use);
        try testing.expectEqual(a.refuses_tools, b.refuses_tools);
        try testing.expectEqual(a.has_reasoning, b.has_reasoning);
        try testing.expectEqual(a.supports_fast_mode, b.supports_fast_mode);
        try testing.expectEqual(a.supports_ultrafast_mode, b.supports_ultrafast_mode);
        try testing.expectEqual(a.has_vision, b.has_vision);
        try testing.expectEqual(a.has_file_input, b.has_file_input);
        try testing.expectEqual(a.has_web_search, b.has_web_search);
        try testing.expectEqual(a.has_explicit_caching, b.has_explicit_caching);
        try testing.expectEqual(a.has_implicit_caching, b.has_implicit_caching);
        try testing.expectEqual(a.context_window, b.context_window);
        try testing.expectEqual(a.max_tokens, b.max_tokens);
        try testing.expectEqual(a.token_pass, b.token_pass);
    }
}

test "a catalog copy reads back every field it was written with" {
    const alloc = testing.allocator;
    var entries = try fullCatalog(alloc);
    defer model_catalog.freeModelCatalog(alloc, &entries);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try encode(alloc, &out.writer, entries.items);
    var again = try decode(alloc, out.written());
    defer model_catalog.freeModelCatalog(alloc, &again);
    try expectSameCatalog(entries.items, again.items);
}

test "a catalog copy refuses another version, unsafe text, and bad effort names whole" {
    const alloc = testing.allocator;
    const refused = [_][]const u8{
        "",
        "[]",
        "{\"version\":2,\"models\":[]}",
        "{\"version\":1,\"models\":[{\"id\":\"\",\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a\\u001b[2J\",\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\",\"reasoning_efforts\":[\"x y\"]}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\"},{\"id\":\"b\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\",\"fast_variant_of\":\"\"}]}",
    };
    for (refused) |bytes| try testing.expectError(error.InvalidCopy, decode(alloc, bytes));
}

test "a catalog with an adapter's alternate id is not stored" {
    const alloc = testing.allocator;
    var entries = try fullCatalog(alloc);
    defer model_catalog.freeModelCatalog(alloc, &entries);
    entries.items[0].alternate_id = "model-a";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try testing.expectError(error.NotStorable, encode(alloc, &out.writer, entries.items));
}

test "a catalog copy decode frees everything when an allocation fails" {
    const alloc = testing_allocator.no_resize;
    var entries = try fullCatalog(alloc);
    defer model_catalog.freeModelCatalog(alloc, &entries);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try encode(alloc, &out.writer, entries.items);
    const Decode = struct {
        fn run(a: Allocator, bytes: []const u8) !void {
            var got = try decode(a, bytes);
            model_catalog.freeModelCatalog(a, &got);
        }
    };
    try testing.checkAllAllocationFailures(alloc, Decode.run, .{out.written()});
}

test "each place, team, and kind of access gets its own copy file" {
    const authenticated: model_catalog.AccessMetadata = .{ .level = .authenticated, .source = .fx_login, .public_only_reason = null, .private_models_may_be_hidden = false };
    const public: model_catalog.AccessMetadata = .{ .level = .public_only, .source = null, .public_only_reason = .no_credential, .private_models_may_be_hidden = true };
    const a = fileName("https://gateway/a\nteam_1", authenticated);
    const same = fileName("https://gateway/a\nteam_1", authenticated);
    const other_team = fileName("https://gateway/a\nteam_2", authenticated);
    const other_access = fileName("https://gateway/a\nteam_1", public);
    try testing.expectEqualStrings(&a, &same);
    try testing.expect(!std.mem.eql(u8, &a, &other_team));
    try testing.expect(!std.mem.eql(u8, &a, &other_access));
    try testing.expect(std.mem.endsWith(u8, &a, ".json"));
}

/// A home folder in the test's temp folder, with no fx folder yet.
const TestHome = struct {
    tmp: testing.TmpDir,
    path: []u8,

    const copy_name = "copy.json";

    fn init(alloc: Allocator) !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".") };
    }

    fn deinit(self: *TestHome, alloc: Allocator) void {
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn writeCopy(self: *const TestHome, alloc: Allocator) !void {
        var entries = try fullCatalog(alloc);
        defer model_catalog.freeModelCatalog(alloc, &entries);
        const bytes = try encodeAlloc(alloc, entries.items);
        defer alloc.free(bytes);
        try writeBytes(alloc, self.path, copy_name, bytes);
    }

    fn mode(self: *const TestHome, sub_path: []const u8) !u32 {
        const stat = try self.tmp.dir.statFile(io_mod.getIo(), sub_path, .{ .follow_symlinks = false });
        return stat.permissions.toMode() & 0o777;
    }
};

test "a written catalog copy is private and reads back, and a copy others can read is refused" {
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);

    try testing.expect((try read(alloc, home.path, TestHome.copy_name)) == null);
    var entries = try fullCatalog(alloc);
    defer model_catalog.freeModelCatalog(alloc, &entries);
    const bytes = try encodeAlloc(alloc, entries.items);
    defer alloc.free(bytes);
    try writeBytes(alloc, home.path, TestHome.copy_name, bytes);
    var again = (try read(alloc, home.path, TestHome.copy_name)).?;
    defer model_catalog.freeModelCatalog(alloc, &again);
    try expectSameCatalog(entries.items, again.items);

    // The write made a fresh fx folder too, and only its owner may read it.
    try testing.expectEqual(@as(u32, 0o700), try home.mode(".fx"));
    try testing.expectEqual(@as(u32, 0o700), try home.mode(".fx/model-catalog"));
    try testing.expectEqual(@as(u32, 0o600), try home.mode(".fx/model-catalog/copy.json"));

    const io = io_mod.getIo();
    var file = try home.tmp.dir.openFile(io, ".fx/model-catalog/copy.json", .{});
    try file.setPermissions(io, .fromMode(0o644));
    file.close(io);
    try testing.expectError(error.InvalidCopy, read(alloc, home.path, TestHome.copy_name));
}

test "a FIFO at a catalog copy's name is refused at once, never waited on" {
    if (comptime @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    try home.writeCopy(alloc);
    const io = io_mod.getIo();
    try home.tmp.dir.deleteFile(io, ".fx/model-catalog/copy.json");
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ home.path, ".fx", "model-catalog", TestHome.copy_name });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();
    const copy = read(alloc, home.path, TestHome.copy_name);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    if (copy) |entries| {
        if (entries) |list| {
            var owned = list;
            model_catalog.freeModelCatalog(alloc, &owned);
        }
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "a catalog copy is never read through a symlinked copy folder or fx folder" {
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    // A private folder elsewhere that holds a valid copy.
    try home.writeCopy(alloc);
    const io = io_mod.getIo();
    try home.tmp.dir.rename(".fx", home.tmp.dir, "elsewhere", io);
    try home.tmp.dir.createDir(io, ".fx", .fromMode(0o700));

    home.tmp.dir.symLink(io, "../elsewhere/model-catalog", ".fx/model-catalog", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectError(error.DurablePathUnsafe, read(alloc, home.path, TestHome.copy_name));

    try home.tmp.dir.deleteFile(io, ".fx/model-catalog");
    try home.tmp.dir.deleteDir(io, ".fx");
    try home.tmp.dir.symLink(io, "elsewhere", ".fx", .{ .is_directory = true });
    try testing.expectError(error.DurablePathUnsafe, read(alloc, home.path, TestHome.copy_name));
    // Nor is one written through it.
    try testing.expectError(error.DurablePathUnsafe, home.writeCopy(alloc));
}

test "a catalog copy with a second link, or larger than a copy can be, is refused" {
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    try home.writeCopy(alloc);
    const io = io_mod.getIo();
    try home.tmp.dir.hardLink(".fx/model-catalog/copy.json", home.tmp.dir, ".fx/model-catalog/linked.json", io, .{});
    try testing.expectError(error.InvalidCopy, read(alloc, home.path, TestHome.copy_name));

    try home.tmp.dir.deleteFile(io, ".fx/model-catalog/linked.json");
    var file = try home.tmp.dir.openFile(io, ".fx/model-catalog/copy.json", .{ .mode = .read_write });
    try file.setLength(io, max_file_bytes + 1);
    file.close(io);
    try testing.expectError(error.InvalidCopy, read(alloc, home.path, TestHome.copy_name));
}

test "a catalog copy rejects expired or future-skewed mtime, skips unchanged rewrite, and prunes past max_cached_catalogs" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);

    const bytes = "{\"version\":1,\"models\":[{\"id\":\"lab/model-a\",\"model_type\":\"language\"}]}";
    try writeBytes(alloc, home.path, TestHome.copy_name, bytes);
    const before = try home.tmp.dir.statFile(io, ".fx/model-catalog/copy.json", .{ .follow_symlinks = false });

    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    const two_hours_ago: std.Io.Timestamp = .{ .nanoseconds = now_ns - @as(i96, 2 * std.time.ms_per_hour) * std.time.ns_per_ms };
    try home.tmp.dir.setTimestamps(io, ".fx/model-catalog/copy.json", .{ .modify_timestamp = .{ .new = two_hours_ago } });
    // Identical bytes refresh mtime without replacing the file inode.
    try writeBytes(alloc, home.path, TestHome.copy_name, bytes);
    const after = try home.tmp.dir.statFile(io, ".fx/model-catalog/copy.json", .{ .follow_symlinks = false });
    try testing.expectEqual(before.inode, after.inode);
    try testing.expect(after.mtime.nanoseconds > two_hours_ago.nanoseconds);

    const expired: std.Io.Timestamp = .{ .nanoseconds = now_ns - @as(i96, default_ttl_ms + 60_000) * std.time.ns_per_ms };
    try home.tmp.dir.setTimestamps(io, ".fx/model-catalog/copy.json", .{ .modify_timestamp = .{ .new = expired } });
    try testing.expect((try read(alloc, home.path, TestHome.copy_name)) == null);

    const future: std.Io.Timestamp = .{ .nanoseconds = now_ns + @as(i96, max_future_skew_ms + 60_000) * std.time.ns_per_ms };
    try home.tmp.dir.setTimestamps(io, ".fx/model-catalog/copy.json", .{ .modify_timestamp = .{ .new = future } });
    try testing.expect((try read(alloc, home.path, TestHome.copy_name)) == null);

    try home.tmp.dir.deleteFile(io, ".fx/model-catalog/copy.json");
    const total = max_cached_catalogs + 3;
    for (0..total) |idx| {
        const fname = try alloc.print("entry-{d:0>3}.json", .{idx});
        defer alloc.free(fname);
        try writeBytes(alloc, home.path, fname, bytes);
        const rel = try alloc.print(".fx/model-catalog/{s}", .{fname});
        defer alloc.free(rel);
        const ts: std.Io.Timestamp = .{ .nanoseconds = now_ns - @as(i96, @intCast(total - idx)) * std.time.ns_per_s };
        try home.tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = ts } });
    }
    var dir = try home.tmp.dir.openDir(io, ".fx/model-catalog", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".json")) count += 1;
    }
    try testing.expectEqual(max_cached_catalogs, count);
    try testing.expectError(error.FileNotFound, home.tmp.dir.statFile(io, ".fx/model-catalog/entry-000.json", .{}));
    _ = try home.tmp.dir.statFile(io, ".fx/model-catalog/entry-066.json", .{});
}

const fuzz_buffer_bytes = 4096;

fn fuzzDecode(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const alloc = testing.allocator;
    var entries = decode(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidCopy => return,
    };
    defer model_catalog.freeModelCatalog(alloc, &entries);
    try testing.expect(entries.items.len <= max_entries);
    // What reads writes back the same.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try encode(alloc, &out.writer, entries.items);
    var again = try decode(alloc, out.written());
    defer model_catalog.freeModelCatalog(alloc, &again);
    try expectSameCatalog(entries.items, again.items);
}

test "a model catalog copy decodes or is refused on fuzzed bytes, and what decodes writes back the same" {
    try testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1,\"models\":[]}",
            "{\"version\":1,\"models\":[{\"id\":\"lab/model-a\",\"model_type\":\"language\",\"reasoning_efforts\":[\"auto\",\"high\"],\"context_window\":400000}]}",
            "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\",\"name\":\"\\u0000\\ud800\"}]}",
            "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\",\"context_window\":-1}]}",
            "{\"version\":1,\"models\":[{\"id\":\"a\",\"model_type\":\"language\",\"id\":\"b\"}]}",
            "{\"version\":2,\"models\":[]}",
        }) ++ @import("fuzz_corpus").model_catalog_copy.*),
    });
}

test "every saved input of the model_catalog_copy fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").model_catalog_copy, fuzz_buffer_bytes);
}

test "isFresh enforces exact 24 h TTL, future skew, zero, negative, and extreme timestamps" {
    const max_age_ns: i96 = @as(i96, default_ttl_ms) * std.time.ns_per_ms;
    const max_skew_ns: i96 = @as(i96, max_future_skew_ms) * std.time.ns_per_ms;
    const now_ns: i96 = 1_798_000_000 * std.time.ns_per_s;

    try testing.expect(isFresh(now_ns, now_ns));
    try testing.expect(isFresh(now_ns - max_age_ns, now_ns));
    try testing.expect(!isFresh(now_ns - max_age_ns - 1, now_ns));
    try testing.expect(isFresh(now_ns + max_skew_ns, now_ns));
    try testing.expect(!isFresh(now_ns + max_skew_ns + 1, now_ns));
    try testing.expect(!isFresh(0, now_ns));
    try testing.expect(!isFresh(-1, now_ns));
    try testing.expect(!isFresh(std.math.minInt(i64), now_ns));
    try testing.expect(!isFresh(std.math.maxInt(i64), now_ns));
    try testing.expect(!isFresh(std.math.minInt(i96), now_ns));
    try testing.expect(!isFresh(std.math.maxInt(i96), now_ns));
    try testing.expect(!isFresh(std.math.minInt(i96), std.math.maxInt(i96)));
    try testing.expect(!isFresh(std.math.maxInt(i96), std.math.minInt(i96)));
    try testing.expect(isFresh(std.math.minInt(i96), std.math.minInt(i96)));
    try testing.expect(isFresh(std.math.maxInt(i96), std.math.maxInt(i96)));

    var prng = std.Random.DefaultPrng.init(0x7346_c0de_2026);
    const rng = prng.random();
    const min_delta: i64 = @intCast(-max_age_ns * 2);
    const max_delta: i64 = @intCast(max_skew_ns * 2);
    for (0..512) |_| {
        const mtime = now_ns + rng.intRangeAtMost(i64, min_delta, max_delta);
        const diff: i128 = @as(i128, mtime) - @as(i128, now_ns);
        try testing.expectEqual(diff >= -@as(i128, max_age_ns) and diff <= @as(i128, max_skew_ns), isFresh(mtime, now_ns));
    }
    for (0..512) |_| {
        const hi_m: u96 = rng.int(u32);
        const lo_m: u96 = rng.int(u64);
        const hi_n: u96 = rng.int(u32);
        const lo_n: u96 = rng.int(u64);
        const mtime: i96 = @bitCast((hi_m << 64) | lo_m);
        const base: i96 = @bitCast((hi_n << 64) | lo_n);
        const diff: i128 = @as(i128, mtime) - @as(i128, base);
        try testing.expectEqual(diff >= -@as(i128, max_age_ns) and diff <= @as(i128, max_skew_ns), isFresh(mtime, base));
    }
}

test "fileName mixes scope_digest and separates embedded NUL boundaries" {
    const credentials = @import("../auth/credentials.zig");
    const acct_a = model_catalog.AccessMetadata.init(credentials.catalogAccessForCredentialAndAccount(.fx_login, "tok_1", "team_1", "acct_a"));
    const acct_a_renewed = model_catalog.AccessMetadata.init(credentials.catalogAccessForCredentialAndAccount(.fx_login, "tok_2", "team_1", "acct_a"));
    const acct_b = model_catalog.AccessMetadata.init(credentials.catalogAccessForCredentialAndAccount(.fx_login, "tok_1", "team_1", "acct_b"));
    const team_b = model_catalog.AccessMetadata.init(credentials.catalogAccessForCredentialAndAccount(.fx_login, "tok_1", "team_2", "acct_a"));

    const name_a = fileName("shared-scope", acct_a);
    try testing.expectEqualStrings(&name_a, &fileName("shared-scope", acct_a_renewed));
    try testing.expect(!std.mem.eql(u8, &name_a, &fileName("shared-scope", acct_b)));
    try testing.expect(!std.mem.eql(u8, &name_a, &fileName("shared-scope", team_b)));

    // Exact outer digest layout: scope \0 level \0 source \0 public_only_reason \0 scope_digest.
    var expected = Sha256.init(.{});
    expected.update("shared-scope\x00authenticated\x00fx_login\x00\x00");
    expected.update(&acct_a.scope_digest);
    const expected_name = std.fmt.bytesToHex(expected.finalResult(), .lower) ++ file_extension.*;
    try testing.expectEqualStrings(&expected_name, &name_a);

    // Embedded NUL bytes in scope cannot collide with level, source, or reason delimiters.
    const pub_none = model_catalog.AccessMetadata.init(.{ .public_only = .no_credential });
    const nul_scope_a = fileName("x\x00authenticated\x00fx_login\x00", pub_none);
    const nul_scope_b = fileName("x", acct_a);
    const nul_scope_c = fileName("x\x00", pub_none);
    try testing.expect(!std.mem.eql(u8, &nul_scope_a, &nul_scope_b));
    try testing.expect(!std.mem.eql(u8, &nul_scope_a, &nul_scope_c));
    try testing.expect(!std.mem.eql(u8, &nul_scope_b, &nul_scope_c));
}

test "fileName and scope_digest match canonical tuple identity across seeded random inputs" {
    const credentials = @import("../auth/credentials.zig");
    const alloc = testing.allocator;
    const AuthSource = @FieldType(@FieldType(credentials.CatalogAccess, "authenticated"), "source");
    const all_sources = [_]AuthSource{
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
        .chatgpt_subscription,
        .grok_subscription,
        .gemini_api_key,
        .google_subscription,
    };
    comptime std.debug.assert(all_sources.len == @typeInfo(AuthSource).@"enum".field_names.len);
    const public_cases = [_]credentials.CatalogAccess{
        .{ .public_only = .no_credential },
        .{ .public_only = .fx_login_team_required },
        .{ .public_only = .fx_login_refresh_required },
        .{ .public_only = .{ .credential_refresh_required = .fx_login } },
        .{ .public_only = .{ .credential_refresh_failed = .grok_subscription } },
        .{ .public_only = .{ .authenticated_credential_rejected = .ai_gateway_api_key } },
        .{ .public_only = .chatgpt_subscription },
        .{ .public_only = .grok_subscription },
    };
    const pool = [_][]const u8{ "", "a", "b", "c", "ab", "bc", "a\x00b", "a\x00", "\x00b", "a\nb", "tok_1", "tok_2" };
    const alphabet = "abc\x00\n\x01\xff";
    const H = struct {
        fn pickBytes(rng: std.Random, buf: *[16]u8) []const u8 {
            if (rng.intRangeLessThan(u8, 0, 10) < 6) {
                const chosen = pool[rng.intRangeLessThan(usize, 0, pool.len)];
                @memcpy(buf[0..chosen.len], chosen);
                return buf[0..chosen.len];
            }
            const len = rng.intRangeAtMost(usize, 0, buf.len);
            for (buf[0..len]) |*b| {
                b.* = if (rng.boolean()) alphabet[rng.intRangeLessThan(usize, 0, alphabet.len)] else rng.int(u8);
            }
            return buf[0..len];
        }

        fn pickOpt(rng: std.Random, buf: *[16]u8) ?[]const u8 {
            return if (rng.intRangeLessThan(u8, 0, 3) == 0) null else pickBytes(rng, buf);
        }

        fn appendOpt(a: Allocator, out: *std.ArrayList(u8), value: ?[]const u8) !void {
            if (value) |bytes| {
                try out.append(a, 1);
                var len_le: [4]u8 = undefined;
                std.mem.writeInt(u32, &len_le, @intCast(bytes.len), .little);
                try out.appendSlice(a, &len_le);
                try out.appendSlice(a, bytes);
            } else {
                try out.append(a, 0);
            }
        }
    };

    var by_key: std.StringHashMapUnmanaged(FileName) = .empty;
    defer {
        var it = by_key.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        by_key.deinit(alloc);
    }
    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_names.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        seen_names.deinit(alloc);
    }
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(alloc);

    var prng = std.Random.DefaultPrng.init(0xca1a_109c_2026_0001);
    const rng = prng.random();
    var hits: usize = 0;

    for (0..2048) |_| {
        var scope_buf: [16]u8 = undefined;
        var acct_buf: [16]u8 = undefined;
        var team_buf: [16]u8 = undefined;
        var cred_buf: [16]u8 = undefined;
        const scope = H.pickBytes(rng, &scope_buf);
        const kind = rng.intRangeLessThan(u8, 0, 10);
        const access: credentials.CatalogAccess = if (kind == 0)
            public_cases[rng.intRangeLessThan(usize, 0, public_cases.len)]
        else if (kind == 1)
            .host_managed
        else
            .{ .authenticated = .{
                .source = all_sources[rng.intRangeLessThan(usize, 0, all_sources.len)],
                .credential = H.pickBytes(rng, &cred_buf),
                .team_context = H.pickOpt(rng, &team_buf),
                .account_id = H.pickOpt(rng, &acct_buf),
                .authority = if (rng.boolean()) .automatic else .explicit,
            } };

        key.clearRetainingCapacity();
        try H.appendOpt(alloc, &key, scope);
        switch (access) {
            .public_only => |p| {
                try key.append(alloc, 0);
                try H.appendOpt(alloc, &key, @tagName(p));
                try H.appendOpt(alloc, &key, if (access.credentialSource()) |s| @tagName(s) else null);
            },
            .host_managed => try key.append(alloc, 1),
            .authenticated => |a| {
                const has_account = a.account_id != null and a.account_id.?.len > 0;
                const effective_token: ?[]const u8 = switch (a.source) {
                    .fx_login, .chatgpt_subscription, .grok_subscription, .google_subscription => if (has_account) null else a.credential,
                    .vercel_oidc_token => null,
                    .ai_gateway_api_key, .stored_key, .gemini_api_key => a.credential,
                };
                try key.append(alloc, 2);
                try H.appendOpt(alloc, &key, @tagName(a.source));
                try H.appendOpt(alloc, &key, a.account_id);
                try H.appendOpt(alloc, &key, a.team_context);
                try H.appendOpt(alloc, &key, effective_token);
            },
        }

        const name = fileName(scope, model_catalog.AccessMetadata.init(access));
        if (by_key.get(key.items)) |prev| {
            try testing.expectEqualStrings(&prev, &name);
            hits += 1;
        } else {
            try testing.expect(!seen_names.contains(&name));
            try by_key.ensureUnusedCapacity(alloc, 1);
            try seen_names.ensureUnusedCapacity(alloc, 1);
            const owned_key = try alloc.dupe(u8, key.items);
            errdefer alloc.free(owned_key);
            const owned_name = try alloc.dupe(u8, &name);
            by_key.putAssumeCapacity(owned_key, name);
            seen_names.putAssumeCapacity(owned_name, {});
        }
    }
    try testing.expect(hits > 0);
    try testing.expect(seen_names.count() > 256);
}
