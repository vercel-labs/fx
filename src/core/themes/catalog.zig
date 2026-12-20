//! Every theme fx can show, in the order `/theme` lists them: `off` and `fx`,
//! the themes fx ships, the files in `~/.fx/themes`, then enabled mods'
//! themes. A file that does not load is listed with why. A scan reads only
//! the files that changed since the scan it starts from.

const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiments = @import("../config/experiments.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const mod_registry = @import("../mods/registry.zig");
const source = @import("source.zig");
const mods_included = @import("../config/experiment_build.zig").native;
const mods_mod = if (mods_included) @import("../mods/mods.zig") else struct {};

const Allocator = std.mem.Allocator;

pub const Kind = enum { reserved, shipped, file, mod };

pub const Entry = struct {
    /// The name `/theme` takes. A file whose name it cannot take keeps its
    /// file name here, made safe to draw.
    name: []const u8,
    kind: Kind,
    /// The mod that has the theme, for `.mod`.
    mod: ?[]const u8 = null,
    /// What a shipped or reserved theme looks like.
    description: []const u8 = "",
    /// The mode a file's theme is for; null for a theme with both.
    light: ?bool = null,
    /// Why the file does not load; null when it does.
    problem: ?source.Problem = null,
    /// The parser's first error, for a file that is not a theme fx can read.
    detail: ?[]const u8 = null,
};

/// A theme name that more than one enabled mod has, so neither mod's loads.
pub const Clash = struct {
    name: []const u8,
    mods: []const []const u8,
};

/// What a file was when a scan read it, so the next scan reads it again
/// only when it changed.
const Stamp = struct {
    path: []const u8,
    inode: std.Io.File.INode,
    size: u64,
    mtime: i96,
    ctime: i96,
    inspection: source.Inspection,

    fn matches(self: Stamp, stat: std.Io.File.Stat) bool {
        return self.inode == stat.inode and self.size == stat.size and
            self.mtime == stat.mtime.nanoseconds and self.ctime == stat.ctime.nanoseconds;
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    clashes: []const Clash = &.{},
    stamps: []const Stamp = &.{},
    /// A folder held more than `max_files_per_folder` theme files, so the
    /// list leaves some out.
    capped: bool = false,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Snapshot, name: []const u8) ?*const Entry {
        return findEntry(self.entries, name);
    }

    /// Whether `other` lists the same themes the same way.
    fn sameList(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.entries.len != other.entries.len or self.clashes.len != other.clashes.len) return false;
        if (self.capped != other.capped) return false;
        for (self.entries, other.entries) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.kind != b.kind or a.light != b.light or a.problem != b.problem) return false;
            if (!std.mem.eql(u8, a.detail orelse "", b.detail orelse "")) return false;
            if (!std.mem.eql(u8, a.mod orelse "", b.mod orelse "")) return false;
        }
        for (self.clashes, other.clashes) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.mods.len != b.mods.len) return false;
        }
        return true;
    }
};

/// The folders a scan reads. Null skips one.
pub const Dirs = struct {
    user: ?[]const u8 = null,
    mods: ?[]const u8 = null,

    /// The profile's theme and mods folders, in `alloc`.
    pub fn ofProfile(alloc: Allocator) !Dirs {
        const home = io_mod.homeDir() orelse return .{};
        return .{
            .user = try profile_paths.rootPath(alloc, home, &.{"themes"}),
            .mods = if (comptime mods_included) (if (experiments.on(.mods)) try profile_paths.modsDir(alloc, home) else null) else null,
        };
    }
};

/// Most theme files one folder lists, so a folder of thousands of files
/// cannot hold the scan or the menu.
pub const max_files_per_folder = 500;

/// Lists every theme in `dirs`. A file whose stamp in `previous` still
/// matches keeps what that scan found, unread.
pub fn scan(gpa: Allocator, dirs: Dirs, previous: ?*const Snapshot, cancel: ?*const std.atomic.Value(bool)) !Snapshot {
    var snapshot: Snapshot = .{ .arena = .init(gpa) };
    errdefer snapshot.deinit();
    const arena = snapshot.arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var stamps: std.ArrayList(Stamp) = .empty;

    try entries.append(arena, .{ .name = "off", .kind = .reserved, .description = "the terminal's own colors" });
    try entries.append(arena, .{ .name = "fx", .kind = .reserved, .description = "fx's own colors, the default" });

    var scanner: FolderScanner = .{ .arena = arena, .gpa = gpa, .previous = previous, .stamps = &stamps, .cancel = cancel };
    var files: std.ArrayList(Entry) = .empty;
    if (dirs.user) |dir| try scanner.scanFolder(&files, dir, null);
    for (shared_theme.named_themes) |named| {
        // A file of a shipped theme's name is the person's own version of it.
        if (findEntry(files.items, named.name) != null) continue;
        try entries.append(arena, .{ .name = named.name, .kind = .shipped, .description = named.description });
    }
    try entries.appendSlice(arena, files.items);

    var clashes: std.ArrayList(Clash) = .empty;
    if (comptime mods_included) {
        if (dirs.mods) |mods_dir| try scanner.scanMods(&entries, &clashes, mods_dir);
    }

    snapshot.entries = try entries.toOwnedSlice(arena);
    snapshot.clashes = try clashes.toOwnedSlice(arena);
    snapshot.stamps = try stamps.toOwnedSlice(arena);
    snapshot.capped = scanner.capped;
    return snapshot;
}

const FolderScanner = struct {
    arena: Allocator,
    gpa: Allocator,
    previous: ?*const Snapshot,
    stamps: *std.ArrayList(Stamp),
    cancel: ?*const std.atomic.Value(bool),
    capped: bool = false,

    fn cancelled(self: *const FolderScanner) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }

    /// Appends an entry for each `.json` file in `dir_path`, sorted by name.
    fn scanFolder(self: *FolderScanner, out: *std.ArrayList(Entry), dir_path: []const u8, mod_name: ?[]const u8) !void {
        const io = io_mod.getIo();
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
            if (err != error.FileNotFound and err != error.NotDir) {
                debug_trace.logf("theme", "theme_catalog_folder_unreadable err={s}", .{@errorName(err)});
            }
            return;
        };
        defer dir.close(io);
        const start = out.items.len;
        var it = dir.iterate();
        var listed: usize = 0;
        while (it.next(io) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_listing_stopped err={s}", .{@errorName(err)});
            break :blk null;
        }) |item| {
            if (self.cancelled()) return;
            if (!std.mem.endsWith(u8, item.name, ".json") or item.name.len == ".json".len) continue;
            if (listed == max_files_per_folder) {
                debug_trace.logf("theme", "theme_catalog_folder_capped max={d}", .{max_files_per_folder});
                self.capped = true;
                break;
            }
            listed += 1;
            const stem = item.name[0 .. item.name.len - ".json".len];
            try out.append(self.arena, try self.entryFor(dir, dir_path, stem, mod_name));
        }
        sort_utils.sort(Entry, out.items[start..], {}, entryLessThan);
    }

    fn entryFor(self: *FolderScanner, dir: std.Io.Dir, dir_path: []const u8, stem: []const u8, mod_name: ?[]const u8) !Entry {
        const kind: Kind = if (mod_name == null) .file else .mod;
        const mod = if (mod_name) |name| try self.arena.dupe(u8, name) else null;
        if (!source.validThemeName(stem)) {
            const shown = try self.arena.print("{f}", .{text_utils.terminalSafe(stem)});
            return .{ .name = shown, .kind = kind, .mod = mod, .problem = .bad_name };
        }
        const name = try self.arena.dupe(u8, stem);
        for (@import("themes.zig").reserved_values) |word| {
            if (std.ascii.eqlIgnoreCase(stem, word)) return .{ .name = name, .kind = kind, .mod = mod, .problem = .reserved_name };
        }
        // A mod's file is read only as itself, as the loader reads it.
        const inspection = try self.inspect(dir, dir_path, stem, if (mod_name == null) .follow else .no_follow);
        return switch (inspection) {
            .light => |light| .{ .name = name, .kind = kind, .mod = mod, .light = light },
            .broken => |failure| .{
                .name = name,
                .kind = kind,
                .mod = mod,
                .problem = failure.problem,
                .detail = if (failure.detail.text()) |text| try self.arena.dupe(u8, text) else null,
            },
            // Removed while the folder was read.
            .absent => .{ .name = name, .kind = kind, .mod = mod, .problem = .unreadable },
        };
    }

    /// The file's inspection from the previous scan when its stamp still
    /// matches; otherwise reads it.
    fn inspect(self: *FolderScanner, dir: std.Io.Dir, dir_path: []const u8, stem: []const u8, links: io_mod.FinalSymlinkPolicy) !source.Inspection {
        const io = io_mod.getIo();
        const file_name = try fmt_rt.allocPrint(self.arena, "{s}.json", .{stem});
        const path = try std.Io.Dir.path.join(self.arena, &.{ dir_path, file_name });
        const stat = dir.statFile(io, file_name, .{ .follow_symlinks = true }) catch
            return source.inspectFile(self.gpa, dir_path, stem, links);
        if (self.previous) |previous| {
            for (previous.stamps) |stamp| {
                if (std.mem.eql(u8, stamp.path, path) and stamp.matches(stat)) {
                    try self.stamps.append(self.arena, .{ .path = path, .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds, .inspection = stamp.inspection });
                    return stamp.inspection;
                }
            }
        }
        const inspection = try source.inspectFile(self.gpa, dir_path, stem, links);
        try self.stamps.append(self.arena, .{ .path = path, .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds, .inspection = inspection });
        return inspection;
    }

    /// Appends each enabled mod's themes that no earlier source has. A name
    /// two mods have loads from neither: it is listed with why unless fx
    /// ships a theme of that name, and recorded in `clashes` for `fx doctor`.
    fn scanMods(self: *FolderScanner, entries: *std.ArrayList(Entry), clashes: *std.ArrayList(Clash), mods_dir: []const u8) !void {
        const Ctx = struct { scanner: *FolderScanner, entries: *std.ArrayList(Entry), clashes: *std.ArrayList(Clash) };
        const Body = struct {
            fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror!void {
                const scanner = ctx.scanner;
                for (pinned.problems) |problem| {
                    debug_trace.logf("theme", "mod_pin_skipped op=theme_catalog problem={s}", .{problem});
                }
                var roots = try pinned.roots(scanner.gpa, .themes);
                defer roots.deinit(scanner.gpa);
                var found: std.ArrayList(Entry) = .empty;
                for (roots.items) |root| {
                    if (scanner.cancelled()) return;
                    try scanner.scanFolder(&found, root.path, root.mod_name);
                }
                const before = ctx.entries.items.len;
                for (found.items) |entry| {
                    // The person's file wins, as the loader finds it first.
                    if (hasFileEntry(ctx.entries.items[0..before], entry.name)) continue;
                    var owners: std.ArrayList([]const u8) = .empty;
                    for (found.items) |other| {
                        if (std.mem.eql(u8, other.name, entry.name)) try owners.append(scanner.arena, other.mod.?);
                    }
                    // A name fx keeps for its own values, or one it cannot
                    // take, never loads from a mod, so mods that have it do
                    // not clash: it is listed once, at its first mod, with why.
                    if (entry.problem == .reserved_name or entry.problem == .bad_name) {
                        if (std.mem.eql(u8, owners.items[0], entry.mod.?)) try ctx.entries.append(scanner.arena, entry);
                        continue;
                    }
                    const shipped_index = for (ctx.entries.items, 0..) |earlier, index| {
                        if (earlier.kind == .shipped and std.mem.eql(u8, earlier.name, entry.name)) break index;
                    } else null;
                    if (owners.items.len == 1) {
                        // One mod's theme stands in for the one fx ships.
                        if (shipped_index) |index| ctx.entries.items[index] = entry else try ctx.entries.append(scanner.arena, entry);
                        continue;
                    }
                    // A clash is listed once, at its first mod. The loader
                    // falls back to the theme fx ships by that name.
                    if (!std.mem.eql(u8, owners.items[0], entry.mod.?)) continue;
                    try ctx.clashes.append(scanner.arena, .{ .name = entry.name, .mods = try owners.toOwnedSlice(scanner.arena) });
                    if (shipped_index == null) {
                        try ctx.entries.append(scanner.arena, .{ .name = entry.name, .kind = .mod, .problem = .in_two_mods });
                    }
                }
            }
        };
        mods_mod.withPinnedMods(self.gpa, mods_dir, Ctx{ .scanner = self, .entries = entries, .clashes = clashes }, void, Body.run) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => debug_trace.logf("theme", "mod_pins_load_failed op=theme_catalog err={s}", .{@errorName(err)}),
        };
    }
};

fn findEntry(entries: []const Entry, name: []const u8) ?*const Entry {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// Whether one of `entries` is the person's own file named `name`. Fx's
/// own `off` and `fx` come first in the list, so the first entry of a name
/// need not be the file.
fn hasFileEntry(entries: []const Entry, name: []const u8) bool {
    for (entries) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

/// What the `/theme` menu says about a theme, in `alloc`.
pub fn describe(alloc: Allocator, entry: *const Entry) ![]const u8 {
    const owner: []const u8 = switch (entry.kind) {
        .reserved, .shipped => return entry.description,
        .file => "your file",
        .mod => if (entry.mod) |mod| try alloc.print("mod {f}", .{text_utils.terminalSafe(mod)}) else "a mod",
    };
    if (entry.problem) |problem| {
        if (problem == .in_two_mods) return "more than one mod has it";
        return fmt_rt.allocPrint(alloc, "{s}{s} {s}", .{ owner, if (entry.kind == .mod) "'s file" else "", problem.text() });
    }
    const mode = if (entry.light) |light| (if (light) ", light" else ", dark") else "";
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ owner, mode });
}

/// The catalog a running fx shows. It starts with the themes that need no
/// file, scans the folders as an Io task when asked, and takes a finished
/// scan in `poll`, so no scan runs on the input path (RULES H3).
pub const Live = struct {
    /// Null until the first `collect`, which lists the themes that need no
    /// file.
    snapshot: ?Snapshot = null,
    task: ?*ScanTask = null,
    /// A scan asked for while one ran, started when that one lands.
    rescan: bool = false,
    rows_arena: ?std.heap.ArenaAllocator = null,
    rows: []const mod_registry.ArgumentCompletion = &.{},
    /// The value the rows mark as current.
    rows_current_buf: [64]u8 = undefined,
    rows_current_len: usize = 0,
    rows_stale: bool = true,
    on_theme: bool = false,
    /// The first `collect` starts a scan, so the folders are read before
    /// the person first types `/theme`.
    scanned: bool = false,

    pub fn deinit(self: *Live, gpa: Allocator) void {
        if (self.task) |task| task.finish(gpa);
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.rows_arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// The last list taken, or the themes that need no file before any.
    pub fn current(self: *Live, gpa: Allocator) !*const Snapshot {
        if (self.snapshot == null) self.snapshot = try scan(gpa, .{}, null, null);
        return &self.snapshot.?;
    }

    /// Starts a scan of the profile's folders, or one after the scan that runs.
    pub fn requestScan(self: *Live, gpa: Allocator) void {
        if (self.task != null) {
            self.rescan = true;
            return;
        }
        const previous = self.current(gpa) catch |err| {
            debug_trace.logf("theme", "theme_catalog_scan_start_failed err={s}", .{@errorName(err)});
            return;
        };
        self.task = ScanTask.start(gpa, previous) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_scan_start_failed err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    /// Takes a finished scan. Returns whether the list changed.
    pub fn poll(self: *Live, gpa: Allocator) bool {
        const task = self.task orelse return false;
        if (!task.done.load(.acquire)) return false;
        self.task = null;
        var changed = false;
        const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
        const scanned = task.take(gpa);
        finished_wait.end();
        if (scanned) |next| {
            var fresh = next;
            if (self.snapshot) |*old| {
                changed = !old.sameList(&fresh);
                old.deinit();
            } else {
                changed = true;
            }
            self.snapshot = fresh;
            if (changed) self.rows_stale = true;
        }
        if (self.rescan) {
            self.rescan = false;
            self.requestScan(gpa);
        }
        return changed;
    }

    /// Follows the composer: typing `/theme` starts a scan, so a file added
    /// since shows in the menu, and a finished scan is taken. `marked` is
    /// the theme the rows mark as current. Returns whether the menu must
    /// repaint.
    pub fn collect(self: *Live, gpa: Allocator, input: []const u8, marked: []const u8) bool {
        const command = std.mem.trimStart(u8, input, " \t");
        const on = std.mem.startsWith(u8, command, "/theme") and
            (command.len == "/theme".len or command["/theme".len] == ' ');
        if (!self.scanned or (on and !self.on_theme)) self.requestScan(gpa);
        self.scanned = true;
        self.on_theme = on;
        var changed = self.poll(gpa);
        if (self.markCurrent(gpa, marked)) changed = true;
        return changed;
    }

    /// The `/theme` completion rows, one per entry.
    pub fn completions(self: *const Live) []const mod_registry.ArgumentCompletion {
        return self.rows;
    }

    fn markCurrent(self: *Live, gpa: Allocator, marked: []const u8) bool {
        const same_mark = std.mem.eql(u8, self.rows_current_buf[0..self.rows_current_len], marked);
        if (!self.rows_stale and same_mark) return false;
        const list = self.current(gpa) catch |err| {
            debug_trace.logf("theme", "theme_rows_failed err={s}", .{@errorName(err)});
            return false;
        };
        var next: std.heap.ArenaAllocator = .init(gpa);
        const rows = buildRows(next.allocator(), list.entries, marked) catch |err| {
            next.deinit();
            debug_trace.logf("theme", "theme_rows_failed err={s}", .{@errorName(err)});
            return false;
        };
        if (self.rows_arena) |*old| old.deinit();
        self.rows_arena = next;
        self.rows = rows;
        self.rows_current_len = @min(marked.len, self.rows_current_buf.len);
        @memcpy(self.rows_current_buf[0..self.rows_current_len], marked[0..self.rows_current_len]);
        self.rows_stale = false;
        return true;
    }
};

/// `entries` in the order `/theme` and `fx theme list` show them: working
/// themes first and broken files last, each in scan order.
pub fn menuOrder(alloc: Allocator, entries: []const Entry) ![]const *const Entry {
    const ordered = try alloc.alloc(*const Entry, entries.len);
    var next: usize = 0;
    for ([_]bool{ false, true }) |broken| {
        for (entries) |*entry| {
            if ((entry.problem != null) != broken) continue;
            ordered[next] = entry;
            next += 1;
        }
    }
    return ordered;
}

/// Whether `entry` is the theme showing when the theme value is `current`.
/// A file that does not load is never the theme showing, even when its name
/// is the one in effect.
pub fn isCurrent(entry: *const Entry, current: []const u8) bool {
    return entry.problem == null and std.mem.eql(u8, entry.name, current);
}

/// The rows the `/theme` menu draws, in `menuOrder`, with the current theme
/// marked.
fn buildRows(alloc: Allocator, entries: []const Entry, current: []const u8) ![]const mod_registry.ArgumentCompletion {
    const ordered = try menuOrder(alloc, entries);
    const rows = try alloc.alloc(mod_registry.ArgumentCompletion, entries.len);
    for (ordered, rows) |entry, *row| {
        const description = try describe(alloc, entry);
        // check_alloc_literals: every caller passes an arena (`next.allocator()` or `arena`).
        row.* = .{
            .full = try fmt_rt.allocPrint(alloc, "/theme {s}", .{entry.name}),
            .description = if (isCurrent(entry, current))
                try fmt_rt.allocPrint(alloc, "{s} · current", .{description})
            else
                description,
        };
    }
    return rows;
}

/// One scan of the profile's folders, run as an Io task that `take` awaits.
const ScanTask = struct {
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    /// The snapshot the scan starts from. `Live` keeps it until it takes
    /// this task's result.
    previous: *const Snapshot,
    dirs_arena: std.heap.ArenaAllocator,
    dirs: Dirs = .{},
    result: ?Snapshot = null,

    fn start(gpa: Allocator, previous: *const Snapshot) !*ScanTask {
        const task = try gpa.create(ScanTask);
        errdefer gpa.destroy(task);
        task.* = .{ .previous = previous, .dirs_arena = .init(gpa) };
        errdefer task.dirs_arena.deinit();
        task.dirs = try Dirs.ofProfile(task.dirs_arena.allocator());
        if (comptime builtin.single_threaded) {
            task.run(gpa);
            return task;
        }
        task.future = std.Io.concurrent(io_mod.getIo(), run, .{ task, gpa }) catch |err| blk: {
            // An Io that cannot run the task beside this thread scans here.
            debug_trace.logf("theme", "theme_catalog_scan_inline err={s}", .{@errorName(err)});
            task.run(gpa);
            break :blk null;
        };
        return task;
    }

    fn run(self: *ScanTask, gpa: Allocator) void {
        self.result = scan(gpa, self.dirs, self.previous, &self.cancel) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_scan_failed err={s}", .{@errorName(err)});
            break :blk null;
        };
        self.done.store(true, .release);
    }

    /// Awaits the task and returns the scan's result, freeing the task.
    fn take(self: *ScanTask, gpa: Allocator) ?Snapshot {
        if (self.future) |*future| future.await(io_mod.getIo());
        const result = self.result;
        self.dirs_arena.deinit();
        gpa.destroy(self);
        return result;
    }

    /// Stops the scan between files and frees it, as fx exits.
    fn finish(self: *ScanTask, gpa: Allocator) void {
        self.cancel.store(true, .release);
        var result = self.take(gpa);
        if (result) |*snapshot| snapshot.deinit();
    }
};

test "the catalog lists off, fx, the shipped themes, the person's files, and mod themes, with why a file does not load" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    const dark = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}";
    const light = "{\"type\":\"light\",\"colors\":{\"hint\":\"#F0F0F0\"}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/cursor-dark.json", .data = dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/Cursor-light.json", .data = light });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/beige.json", .data = dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/half.json", .data = "{" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/off.json", .data = dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/my theme.json", .data = dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/\x1b]0;x.json", .data = dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/notes.txt", .data = "not a theme" });

    const user_dir = try io_mod.dirRealpathAlloc(gpa, tmp.dir, "themes");
    defer gpa.free(user_dir);
    var snapshot = try scan(gpa, .{ .user = user_dir }, null, null);
    defer snapshot.deinit();

    const want = [_]struct { name: []const u8, kind: Kind, problem: ?source.Problem = null, light: ?bool = null }{
        .{ .name = "off", .kind = .reserved },
        .{ .name = "fx", .kind = .reserved },
        .{ .name = "geist", .kind = .shipped },
        .{ .name = "breadbin", .kind = .shipped },
        .{ .name = "dotmatrix", .kind = .shipped },
        // beige.json replaces the beige fx ships.
        .{ .name = "\\x1b]0;x", .kind = .file, .problem = .bad_name },
        .{ .name = "beige", .kind = .file, .light = false },
        .{ .name = "cursor-dark", .kind = .file, .light = false },
        .{ .name = "Cursor-light", .kind = .file, .light = true },
        .{ .name = "half", .kind = .file, .problem = .not_json },
        .{ .name = "my theme", .kind = .file, .problem = .bad_name },
        .{ .name = "off", .kind = .file, .problem = .reserved_name },
    };
    try std.testing.expectEqual(want.len, snapshot.entries.len);
    for (want, snapshot.entries) |expected, entry| {
        try std.testing.expectEqualStrings(expected.name, entry.name);
        try std.testing.expectEqual(expected.kind, entry.kind);
        try std.testing.expectEqual(expected.problem, entry.problem);
        try std.testing.expectEqual(expected.light, entry.light);
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const rows = try buildRows(arena.allocator(), snapshot.entries, "cursor-dark");
    try std.testing.expectEqualStrings("/theme off", rows[0].full);
    try std.testing.expectEqualStrings("the terminal's own colors", rows[0].description.?);
    try std.testing.expectEqualStrings("/theme cursor-dark", rows[6].full);
    try std.testing.expectEqualStrings("your file, dark · current", rows[6].description.?);
    try std.testing.expectEqualStrings("your file, light", rows[7].description.?);
    // Broken files come last, each with why.
    try std.testing.expectEqualStrings("/theme \\x1b]0;x", rows[8].full);
    try std.testing.expectEqualStrings("your file has a name /theme can't take", rows[8].description.?);
    try std.testing.expectEqualStrings("your file is not valid JSON", rows[9].description.?);
    try std.testing.expectEqualStrings("your file has a name fx keeps for its own values", rows[11].description.?);
}

test "only a theme that loads is marked current" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]Entry{
        .{ .name = "fx", .kind = .reserved, .description = "fx's own colors, the default" },
        .{ .name = "fx", .kind = .file, .problem = .reserved_name },
        .{ .name = "half", .kind = .file, .problem = .not_json },
    };
    for ([_][]const u8{ "fx", "half" }) |current| {
        const rows = try buildRows(arena, &entries, current);
        var marked: usize = 0;
        for (rows) |row| {
            const description = row.description orelse continue;
            if (std.mem.endsWith(u8, description, " · current")) marked += 1;
        }
        // fx's own row is the one theme that shows for "fx"; a broken file
        // never shows.
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, current, "fx")) 1 else 0), marked);
    }
}

test "a scan reads again only the files that changed, and sees added and removed files" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/a.json", .data = "{\"type\":\"dark\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/b.json", .data = "{\"type\":\"dark\"}" });
    const user_dir = try io_mod.dirRealpathAlloc(gpa, tmp.dir, "themes");
    defer gpa.free(user_dir);

    var first = try scan(gpa, .{ .user = user_dir }, null, null);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 2), first.stamps.len);

    // Same files: the second scan keeps each stamp's inspection.
    var second = try scan(gpa, .{ .user = user_dir }, &first, null);
    defer second.deinit();
    try std.testing.expect(first.sameList(&second));

    // An edit that breaks a file, an added file, and a removed one all show.
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/a.json", .data = "{\"type\":" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/c.json", .data = "{\"type\":\"light\"}" });
    try tmp.dir.deleteFile(io, "themes/b.json");
    var third = try scan(gpa, .{ .user = user_dir }, &second, null);
    defer third.deinit();
    try std.testing.expect(!second.sameList(&third));
    try std.testing.expectEqual(source.Problem.not_json, third.find("a").?.problem.?);
    try std.testing.expect(third.find("b") == null);
    try std.testing.expectEqual(@as(?bool, true), third.find("c").?.light);
}

test "a folder of more theme files than the catalog lists says it left some out" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    var name_buf: [32]u8 = undefined;
    for (0..max_files_per_folder) |i| {
        var name: std.Io.Writer = .fixed(&name_buf);
        try name.print("themes/t{d}.json", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name.buffered(), .data = "{}" });
    }
    const user_dir = try io_mod.dirRealpathAlloc(gpa, tmp.dir, "themes");
    defer gpa.free(user_dir);

    var full = try scan(gpa, .{ .user = user_dir }, null, null);
    defer full.deinit();
    try std.testing.expect(!full.capped);

    try tmp.dir.writeFile(io, .{ .sub_path = "themes/one-more.json", .data = "{}" });
    var over = try scan(gpa, .{ .user = user_dir }, &full, null);
    defer over.deinit();
    try std.testing.expect(over.capped);
    try std.testing.expect(!full.sameList(&over));
}

test "the menu order puts broken files last and keeps scan order within each group" {
    const entries = [_]Entry{
        .{ .name = "fx", .kind = .reserved },
        .{ .name = "a", .kind = .file, .problem = .not_json },
        .{ .name = "b", .kind = .file, .light = false },
        .{ .name = "c", .kind = .file, .problem = .bad_name },
        .{ .name = "d", .kind = .file, .light = true },
    };
    const ordered = try menuOrder(std.testing.allocator, &entries);
    defer std.testing.allocator.free(ordered);
    var names: [entries.len][]const u8 = undefined;
    for (ordered, &names) |entry, *name| name.* = entry.name;
    try std.testing.expectEqualDeep([_][]const u8{ "fx", "b", "d", "a", "c" }, names);
}

test "mod themes follow the person's files, and a name two mods have is listed with why" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const dark = "{\"type\":\"dark\"}";
    try tmp.dir.createDirPath(io, "user");
    try tmp.dir.createDirPath(io, "mods");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/shared.json", .data = dark });
    for ([_][]const u8{ "alpha", "beta" }) |mod| {
        const manifest = try arena.print("{{\"name\":\"{s}\",\"version\":\"1.0.0\"}}", .{mod});
        try tmp.dir.createDirPath(io, try arena.print("src-{s}/themes", .{mod}));
        try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("src-{s}/mod.json", .{mod}), .data = manifest });
        for ([_][]const u8{ "shared", "clash", "geist" }) |name| {
            try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("src-{s}/themes/{s}.json", .{ mod, name }), .data = dark });
        }
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src-alpha/themes/ocean.json", .data = dark });
    // One mod's dotmatrix stands in for the one fx ships, as the loader picks it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src-beta/themes/dotmatrix.json", .data = dark });
    const mods_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "mods");
    for ([_][]const u8{ "alpha", "beta" }) |mod| {
        const src = try io_mod.dirRealpathAlloc(arena, tmp.dir, try arena.print("src-{s}", .{mod}));
        try std.testing.expect((try mods_mod.add(arena, mods_dir, mod, src)) == .ok);
    }
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "user");

    var snapshot = try scan(gpa, .{ .user = user_dir, .mods = mods_dir }, null, null);
    defer snapshot.deinit();
    try std.testing.expectEqual(Kind.file, snapshot.find("shared").?.kind);
    try std.testing.expectEqualStrings("alpha", snapshot.find("ocean").?.mod.?);
    try std.testing.expectEqual(source.Problem.in_two_mods, snapshot.find("clash").?.problem.?);
    // fx ships geist, so the clash leaves the shipped one in the list.
    try std.testing.expectEqual(Kind.shipped, snapshot.find("geist").?.kind);
    try std.testing.expectEqualStrings("beta", snapshot.find("dotmatrix").?.mod.?);
    try std.testing.expectEqual(@as(usize, 2), snapshot.clashes.len);
    try std.testing.expectEqualStrings("clash", snapshot.clashes[0].name);
    try std.testing.expectEqualStrings("geist", snapshot.clashes[1].name);
    try std.testing.expectEqualStrings("beta", snapshot.clashes[0].mods[1]);
    try std.testing.expectEqualStrings("mod alpha, dark", try describe(arena, snapshot.find("ocean").?));
}

test "a reserved name in two mods is no clash, and the person's file of that name wins" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const dark = "{\"type\":\"dark\"}";
    try tmp.dir.createDirPath(io, "user");
    try tmp.dir.createDirPath(io, "mods");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/off.json", .data = dark });
    for ([_][]const u8{ "alpha", "beta" }) |mod| {
        const manifest = try arena.print("{{\"name\":\"{s}\",\"version\":\"1.0.0\"}}", .{mod});
        try tmp.dir.createDirPath(io, try arena.print("src-{s}/themes", .{mod}));
        try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("src-{s}/mod.json", .{mod}), .data = manifest });
        for ([_][]const u8{ "off", "fx" }) |name| {
            try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("src-{s}/themes/{s}.json", .{ mod, name }), .data = dark });
        }
    }
    const mods_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "mods");
    for ([_][]const u8{ "alpha", "beta" }) |mod| {
        const src = try io_mod.dirRealpathAlloc(arena, tmp.dir, try arena.print("src-{s}", .{mod}));
        try std.testing.expect((try mods_mod.add(arena, mods_dir, mod, src)) == .ok);
    }
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "user");

    var snapshot = try scan(gpa, .{ .user = user_dir, .mods = mods_dir }, null, null);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 0), snapshot.clashes.len);
    var mod_off: usize = 0;
    var mod_fx: usize = 0;
    for (snapshot.entries) |entry| {
        if (entry.kind != .mod) continue;
        try std.testing.expect(entry.problem != .in_two_mods);
        if (std.mem.eql(u8, entry.name, "off")) mod_off += 1;
        if (std.mem.eql(u8, entry.name, "fx")) {
            mod_fx += 1;
            try std.testing.expectEqual(source.Problem.reserved_name, entry.problem.?);
        }
    }
    // The person's off.json shadows both mods'; fx.json is listed once.
    try std.testing.expectEqual(@as(usize, 0), mod_off);
    try std.testing.expectEqual(@as(usize, 1), mod_fx);
}

test "the catalog scan is an Io task its owner awaits, not a thread of its own" {
    try std.testing.expect(!@hasField(ScanTask, "thread"));
    try std.testing.expect(@hasField(ScanTask, "future"));
}

test "the live catalog scans once at the start, and again each time /theme is typed" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/mine.json", .data = "{\"type\":\"dark\"}" });
    const home = try io_mod.dirRealpathAlloc(gpa, tmp.dir, ".");
    defer gpa.free(home);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var live: Live = .{};
    defer live.deinit(gpa);
    const waitForScan = struct {
        fn run(list: *Live) void {
            if (list.task) |task| {
                // A yield that fails only makes the loop spin once more.
                while (!task.done.load(.acquire)) std.Thread.yield() catch {};
            }
        }
    }.run;
    const builtin_rows = 2 + shared_theme.named_themes.len;
    // The first tick lists the themes that need no file and starts a scan.
    try std.testing.expect(live.collect(gpa, "", "fx"));
    try std.testing.expectEqual(builtin_rows, live.completions().len);
    try std.testing.expect(live.task != null);
    waitForScan(&live);
    try std.testing.expect(live.collect(gpa, "", "fx"));
    try std.testing.expectEqualStrings("/theme mine", live.completions()[builtin_rows].full);

    // A file added later shows after /theme is typed, not before.
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/later.json", .data = "{\"type\":\"light\"}" });
    _ = live.collect(gpa, "/the", "fx");
    try std.testing.expect(live.task == null);
    _ = live.collect(gpa, "/theme ", "fx");
    waitForScan(&live);
    try std.testing.expect(live.collect(gpa, "/theme ", "fx"));
    try std.testing.expectEqual(builtin_rows + 2, live.completions().len);
    try std.testing.expectEqualStrings("/theme later", live.completions()[builtin_rows].full);
}
