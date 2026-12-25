//! Finds a theme by name and loads it: a file under `~/.fx/themes`, or a named
//! theme fx ships, in that order. A session keeps the source it found so a
//! terminal light/dark flip reads the same files.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

pub const LoadError = error{ InvalidName, ThemeNotFound, InvalidTheme, OutOfMemory };

/// Returns the sibling variant name for the common `-dark` / `-light`
/// (or `_dark` / `_light`) file naming convention, so a pinned theme can
/// follow the terminal's detected mode: github-dark -> github-light.
/// Returns null when the name carries no recognizable variant suffix.
pub fn siblingName(alloc: std.mem.Allocator, name: []const u8, want_light: bool) !?[]const u8 {
    const suffixes = [_][]const u8{ "-dark", "-light", "_dark", "_light" };
    for (suffixes) |suffix| {
        if (name.len <= suffix.len) continue;
        const tail = name[name.len - suffix.len ..];
        if (!std.ascii.eqlIgnoreCase(tail, suffix)) continue;
        const is_light_suffix = std.mem.find(u8, suffix, "light") != null;
        if (is_light_suffix == want_light) return null;
        const base = name[0 .. name.len - suffix.len];
        // Preserve the suffix capitalization style: GitHub_Light -> GitHub_Dark.
        const replacement: []const u8 = if (std.ascii.isUpper(tail[1]))
            (if (want_light) "Light" else "Dark")
        else
            (if (want_light) "light" else "dark");
        return try fmt_rt.allocPrint(alloc, "{s}{s}{s}", .{ base, suffix[0..1], replacement });
    }
    return null;
}

/// Why a theme file that fx found does not load.
pub const Problem = enum {
    not_json,
    not_a_theme,
    too_large,
    not_a_file,
    unreadable,
    dangling_link,
    /// Only the catalog reports these two, for files /theme cannot pick.
    reserved_name,
    bad_name,
    /// Only a check reports it, for a path or a name with no file.
    missing_file,

    /// What is wrong, as the end of a sentence that names the file.
    pub fn text(self: Problem) []const u8 {
        return switch (self) {
            .not_json => "is not valid JSON",
            .not_a_theme => "is not a theme fx can read",
            .too_large => "is over 1 MB",
            .not_a_file => "is not a file",
            .unreadable => "can't be read",
            .dangling_link => "links to a file that is gone",
            .reserved_name => "has a name fx keeps for its own values",
            .bad_name => "has a name /theme can't take",
            .missing_file => "is not there",
        };
    }
};

/// A sibling name is one byte longer than its theme's at most.
/// A catalog entry's name for a file /theme cannot take is its whole file
/// name, up to 255 bytes, with each byte a terminal acts on written as an
/// escape of up to 4 bytes.
const max_file_name_bytes = 255 * 4;

/// What the parser says is wrong with a file, as `colors.divider "red" is not
/// a color: ...`, cut to fit. Held by value, as `Broken` holds its names.
pub const Detail = struct {
    buf: [max_detail_bytes]u8 = undefined,
    len: usize = 0,

    pub const max_detail_bytes = 200;

    pub fn text(self: *const Detail) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }

    /// `text` cut to fit, at a character's start.
    pub fn fromText(text_in: ?[]const u8) Detail {
        var detail: Detail = .{};
        const found = text_in orelse return detail;
        detail.len = text_utils.utf8BackwardBoundary(found, @min(found.len, detail.buf.len));
        @memcpy(detail.buf[0..detail.len], found[0..detail.len]);
        return detail;
    }

    /// The first error in `report` with a key, or none.
    fn firstError(report: *const shared_theme.Report) Detail {
        var detail: Detail = .{};
        for (report.findings.items) |finding| {
            if (!finding.issue.isError() or finding.path.len == 0) continue;
            var w: std.Io.Writer = .fixed(&detail.buf);
            // A full buffer only cuts the detail short, which is its limit.
            writeFinding(&w, finding) catch {};
            detail.len = text_utils.utf8BackwardBoundary(detail.buf[0..w.end], w.end);
            break;
        }
        return detail;
    }
};

fn writeFinding(w: *std.Io.Writer, finding: shared_theme.Finding) std.Io.Writer.Error!void {
    try w.writeAll(finding.path);
    if (finding.value) |value| try fmt_rt.print(w, " \"{s}\"", .{value});
    try fmt_rt.print(w, " {s}", .{finding.issue.text()});
}

/// Why a theme file fx found does not load, with the parser's first error
/// when there is one.
pub const Failure = struct {
    problem: Problem,
    detail: Detail = .{},
};

/// A theme file that does not load, and where it is. Holds its name by value,
/// so it outlives the memory the lookup used.
pub const Broken = struct {
    problem: Problem,
    file_buf: [max_file_name_bytes]u8 = undefined,
    file_len: usize = 0,
    /// The parser's first error, for a file that is not a theme fx can read.
    detail: Detail = .{},

    /// This broken file with the parser's first error.
    pub fn withDetail(self: Broken, found: Detail) Broken {
        var broken = self;
        broken.detail = found;
        return broken;
    }

    pub fn init(problem: Problem, file_name: []const u8) Broken {
        var broken: Broken = .{ .problem = problem };
        broken.file_len = text_utils.utf8BackwardBoundary(file_name, @min(file_name.len, broken.file_buf.len));
        @memcpy(broken.file_buf[0..broken.file_len], file_name[0..broken.file_len]);
        return broken;
    }

    /// The file's name without `.json`: the theme's own, or its sibling's
    /// when the terminal's mode picked the sibling.
    pub fn file(self: *const Broken) []const u8 {
        return self.file_buf[0..self.file_len];
    }
};

/// What a theme name gives a terminal of one mode.
pub const Resolved = union(enum) {
    theme: shared_theme.Theme,
    /// The theme has no variant for this mode, so fx shows its own colors.
    other_mode,
    /// No source has a theme by this name.
    missing,
    broken: Broken,

    pub fn loaded(self: Resolved) ?shared_theme.Theme {
        return switch (self) {
            .theme => |theme| theme,
            else => null,
        };
    }
};

/// Holds the resolved source of one custom theme name across a session, so
/// terminal dark/light flips read the same source. A different name, as
/// `/theme` picks, finds its own source again.
pub const PinnedSource = if (build_options.libfx) struct {
    pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}

    pub fn resolve(
        _: *@This(),
        _: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        return resolveStateless(theme_alloc, name, terminal_light, options);
    }

    pub fn filesStamp(_: *const @This(), _: []const u8) ?u64 {
        return null;
    }
} else struct {
    kind: enum { uninitialized, none, user } = .uninitialized,
    themes_dir: ?[]u8 = null,
    /// The name the source was found for; `validThemeName` bounds it.
    bound_name_buf: [max_theme_name_bytes]u8 = undefined,
    bound_name_len: usize = 0,

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.themes_dir) |dir| alloc.free(dir);
        self.* = .{};
    }

    /// What `name` gives a terminal of that mode. `source_alloc` holds the
    /// source the pin keeps, and is the allocator `deinit` takes; a loaded
    /// theme lives in `theme_alloc`.
    pub fn resolve(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        const home = io_mod.homeDir();
        const user_dir = if (home) |h| try profile_paths.rootPath(theme_alloc, h, &.{"themes"}) else null;
        defer if (user_dir) |d| theme_alloc.free(d);
        return self.resolveIn(source_alloc, theme_alloc, user_dir, name, terminal_light, options);
    }

    /// `resolve` with the theme folder given.
    fn resolveIn(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        user_themes_dir: ?[]const u8,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        if (!validThemeName(name)) {
            debug_trace.logf("theme", "custom_theme_load_failed name={s} err=InvalidName", .{name});
            return .missing;
        }
        if (self.kind != .uninitialized and !std.mem.eql(u8, self.bound_name_buf[0..self.bound_name_len], name)) {
            // The pin belongs to the name it was found for.
            self.deinit(source_alloc);
        }
        switch (self.kind) {
            .none => return resolveShipped(theme_alloc, name, terminal_light, options),
            .user => {
                const dir = self.themes_dir orelse return .missing;
                return resolveFromDir(theme_alloc, dir, name, terminal_light, options);
            },
            .uninitialized => {},
        }
        @memcpy(self.bound_name_buf[0..name.len], name);
        self.bound_name_len = name.len;

        if (user_themes_dir) |dir| {
            if (try hasThemeFileInDir(theme_alloc, dir, name)) {
                self.themes_dir = try source_alloc.dupe(u8, dir);
                self.kind = .user;
                return resolveFromDir(theme_alloc, dir, name, terminal_light, options);
            }
        }

        self.kind = .none;
        return resolveShipped(theme_alloc, name, terminal_light, options);
    }

    /// One number for the files `name` loads from in the folder this source
    /// found: the theme's own file and its light and dark siblings, so an
    /// edit to any of them changes it. Null when `name` is not the name this
    /// source was found for, or when fx ships the theme.
    pub fn filesStamp(self: *const @This(), name: []const u8) ?u64 {
        if (self.kind != .user) return null;
        if (!std.mem.eql(u8, self.bound_name_buf[0..self.bound_name_len], name)) return null;
        const dir_path = self.themes_dir orelse return null;
        const io = io_mod.getIo();
        var hasher = std.hash.Wyhash.init(0);
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return hasher.final();
        defer dir.close(io);
        var names_buf: [4 * (max_file_name_bytes + ".json".len)]u8 = undefined;
        var names: std.heap.FixedBufferAllocator = .init(&names_buf);
        const alloc = names.allocator();
        const candidates = [_]?[]const u8{
            name,
            siblingName(alloc, name, true) catch null,
            siblingName(alloc, name, false) catch null,
        };
        for (candidates) |candidate| {
            const stem = candidate orelse continue;
            var file_buf: [max_file_name_bytes + ".json".len + 1]u8 = undefined;
            const file_name = fmt_rt.bufPrint(&file_buf, "{s}.json", .{stem}) catch continue;
            hasher.update(file_name);
            const stat = dir.statFile(io, file_name, .{ .follow_symlinks = true }) catch |err| {
                hasher.update(@errorName(err));
                continue;
            };
            hasher.update(std.mem.asBytes(&stat.inode));
            hasher.update(std.mem.asBytes(&stat.size));
            hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
            hasher.update(std.mem.asBytes(&stat.ctime.nanoseconds));
        }
        return hasher.final();
    }
};

/// Whether the folder has an entry for the theme, whatever it is, so a
/// broken file is found and reported rather than skipped. A folder that
/// cannot be opened has none.
fn hasThemeFileInDir(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8) !bool {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch |err| {
        if (err != error.FileNotFound and err != error.NotDir) {
            debug_trace.logf("theme", "theme_dir_open_failed err={s}", .{@errorName(err)});
        }
        return false;
    };
    defer dir.close(io_mod.getIo());
    const file_name = try fmt_rt.allocPrint(alloc, "{s}.json", .{name});
    defer alloc.free(file_name);
    _ = dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => false,
        else => true,
    };
    return true;
}

test "a FIFO theme file counts as present and reads as not a file, without blocking" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "pipe.json" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const found = try hasThemeFileInDir(alloc, root, "pipe");
    const inspection = try inspectFile(alloc, root, "pipe");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expect(found);
    try std.testing.expectEqual(Problem.not_a_file, inspection.broken.problem);
    try std.testing.expect(!try hasThemeFileInDir(alloc, root, "missing"));
}

/// What `name`'s file in `dir_path` gives a terminal of that mode: the file
/// itself, or the sibling file in the same folder when the file is for the
/// other mode, or else the file itself when it sets its own background, as
/// the terminal's mode does not change how that reads.
fn resolveFromDir(
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    name: []const u8,
    terminal_light: bool,
    options: shared_theme.ParseOptions,
) LoadError!Resolved {
    var own_background: ?shared_theme.Theme = null;
    switch (try readThemeFile(alloc, dir_path, name, options)) {
        // Removed since the folder was read.
        .absent => return .missing,
        .broken => |failure| {
            debug_trace.logf("theme", "custom_theme_load_failed name={s} problem={s}", .{ name, @tagName(failure.problem) });
            return .{ .broken = Broken.init(failure.problem, name).withDetail(failure.detail) };
        },
        .theme => |theme| {
            if (theme.light == terminal_light) return .{ .theme = theme };
            if (theme.background != null) own_background = theme;
        },
    }
    const own_file = if (options.report) |report| report.file else "";
    if (siblingName(alloc, name, terminal_light) catch null) |sibling| {
        defer alloc.free(sibling);
        switch (try readThemeFile(alloc, dir_path, sibling, options)) {
            .absent => {},
            .broken => |failure| {
                debug_trace.logf("theme", "theme_sibling_load_failed name={s} problem={s}", .{ sibling, @tagName(failure.problem) });
                return .{ .broken = Broken.init(failure.problem, sibling).withDetail(failure.detail) };
            },
            .theme => |swapped| {
                if (swapped.light == terminal_light) {
                    debug_trace.logf("theme", "theme_variant_swapped from={s} to={s}", .{ name, sibling });
                    return .{ .theme = swapped };
                }
                // A sibling that declares the same mode as its theme cannot
                // stand in for the other one.
                debug_trace.logf("theme", "theme_sibling_variant_mismatch name={s}", .{sibling});
            },
        }
    }
    if (own_background) |theme| {
        if (options.report) |report| report.file = own_file;
        debug_trace.logf("theme", "theme_variant_kept name={s} reason=own_background", .{name});
        return .{ .theme = theme };
    }
    debug_trace.logf("theme", "theme_variant_fallback name={s} terminal_light={s}", .{ name, if (terminal_light) "true" else "false" });
    return .other_mode;
}

/// Resolves the named theme for the terminal's detected mode: checks
/// `~/.fx/themes/<name>.json` first, then the themes fx ships, and swaps to a
/// sibling variant file in the same source when the variant mismatches.
/// Stateless convenience wrapper; long-lived sessions keep a `PinnedSource` so
/// live updates reuse the resolved source.
pub fn resolveNamed(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    var source: PinnedSource = .{};
    defer source.deinit(alloc);
    return source.resolve(alloc, alloc, name, terminal_light, options);
}

/// What `resolveNamed` found, and where the loader found it.
pub const Found = struct {
    resolved: Resolved,
    /// `file` for `~/.fx/themes`, `shipped` for a theme fx ships, or `none`
    /// when no source has the name.
    source: enum { file, shipped, none },
};

/// `resolveNamed`, with the source the loader read, so a caller never
/// guesses it from another list.
pub fn resolveNamedFound(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Found {
    var source: PinnedSource = .{};
    defer source.deinit(alloc);
    return foundFrom(&source, try source.resolve(alloc, alloc, name, terminal_light, options));
}

fn foundFrom(source: *const PinnedSource, resolved: Resolved) Found {
    if (comptime build_options.libfx) return .{ .resolved = resolved, .source = if (resolved == .theme) .shipped else .none };
    return .{
        .resolved = resolved,
        .source = switch (source.kind) {
            .user => .file,
            .none => if (resolved == .theme) .shipped else .none,
            .uninitialized => .none,
        },
    };
}

fn resolveStateless(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    if (!validThemeName(name)) return .missing;
    if (io_mod.homeDir()) |home| {
        const dir_path = try profile_paths.rootPath(alloc, home, &.{"themes"});
        defer alloc.free(dir_path);
        if (try hasThemeFileInDir(alloc, dir_path, name)) return resolveFromDir(alloc, dir_path, name, terminal_light, options);
    }
    return resolveShipped(alloc, name, terminal_light, options);
}

/// The named theme fx ships, in the variant for the terminal's mode, when no
/// theme file of that name was found.
fn resolveShipped(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    const named = shared_theme.namedTheme(name) orelse {
        debug_trace.logf("theme", "custom_theme_load_failed name={s} err=ThemeNotFound", .{name});
        return .missing;
    };
    return .{ .theme = try parseNamed(alloc, named.bytes(terminal_light), name, options) };
}

/// Whether a theme called `name` loads, from where startup and live updates
/// look: a file under `~/.fx/themes`, or a named theme fx ships.
pub const Check = union(enum) {
    /// It loads for one mode at least; fx stands in for the other with its
    /// own colors.
    loads,
    missing,
    broken: Broken,
};

/// Whether `name` loads for a terminal in `terminal_light` mode, which
/// reads the file for the other mode too when `name` is for that one, as
/// the loader does.
pub fn check(gpa: std.mem.Allocator, name: []const u8, terminal_light: bool) error{OutOfMemory}!Check {
    if (!validThemeName(name)) return .missing;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var source: PinnedSource = .{};
    defer source.deinit(arena.allocator());
    const resolved = source.resolve(arena.allocator(), arena.allocator(), name, terminal_light, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .missing,
    };
    return switch (resolved) {
        .theme, .other_mode => .loads,
        .missing => .missing,
        .broken => |broken| .{ .broken = broken },
    };
}

/// One theme file that `checkName` or `checkPath` read, with every problem
/// it has. Its memory is the arena the check took.
pub const FileCheck = struct {
    /// Where the file is, as `~/.fx/themes/<name>.json` or the path a person gave.
    file: []const u8,
    /// The mode its theme is for; null when it does not load.
    light: ?bool = null,
    /// Why fx cannot read the file, when it cannot.
    problem: ?Problem = null,
    report: shared_theme.Report,

    /// Whether the loader loaded the file: the load's own answer, never
    /// the report's, so a failure the report missed still counts.
    pub fn loads(self: *const FileCheck) bool {
        return self.light != null;
    }
};

/// What checking a theme name found.
pub const NameCheck = union(enum) {
    /// No theme has this name, or it is not a name a theme can have.
    missing,
    /// A theme fx ships, with no file to check.
    shipped,
    /// The theme's own file and its sibling for the other mode, when there
    /// is one, from `~/.fx/themes`.
    files: []const FileCheck,
};

/// Finds `name` as the loader does and reads each of its files with a
/// report. Memory is from `arena`.
pub fn checkName(arena: std.mem.Allocator, name: []const u8) LoadError!NameCheck {
    if (!validThemeName(name)) return .missing;
    if (comptime build_options.libfx) return if (shared_theme.namedTheme(name) != null) .shipped else .missing;
    return checkNameInProfile(arena, name);
}

fn checkNameInProfile(arena: std.mem.Allocator, name: []const u8) LoadError!NameCheck {
    var found: PinnedSource = .{};
    defer found.deinit(arena);
    _ = try found.resolve(arena, arena, name, false, .{});
    const dir = switch (found.kind) {
        .user => found.themes_dir orelse return .missing,
        .none, .uninitialized => return if (shared_theme.namedTheme(name) != null) .shipped else .missing,
    };
    var files: std.ArrayList(FileCheck) = .empty;
    const stems = [_]?[]const u8{ name, try siblingName(arena, name, true), try siblingName(arena, name, false) };
    for (stems, 0..) |candidate, index| {
        const stem = candidate orelse continue;
        // The theme's own file is checked even when it is gone; a sibling only when it is there.
        if (index > 0 and !try hasThemeFileInDir(arena, dir, stem)) continue;
        const file_name = try arena.print("{s}.json", .{stem});
        const file = try profileDisplayPath(arena, dir, file_name);
        try files.append(arena, try checkFile(arena, dir, file_name, stem, file));
    }
    return .{ .files = try files.toOwnedSlice(arena) };
}

/// `file_name` in `dir`, written from the profile's display root, as
/// `~/.fx/themes/x.json`, when `dir` is under the profile.
fn profileDisplayPath(arena: std.mem.Allocator, dir: []const u8, file_name: []const u8) ![]const u8 {
    if (io_mod.homeDir()) |home| {
        const root = try profile_paths.rootDir(arena, home);
        if (std.mem.startsWith(u8, dir, root) and (dir.len == root.len or dir[root.len] == '/')) {
            return arena.print("{s}{s}/{s}", .{ profile_paths.displayRoot(), dir[root.len..], file_name });
        }
    }
    return std.Io.Dir.path.join(arena, &.{ dir, file_name });
}

/// Reads the theme file at `path`, absolute or from the working folder,
/// with a report. Memory is from `arena`.
pub fn checkPath(arena: std.mem.Allocator, path: []const u8) !FileCheck {
    const io = io_mod.getIo();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const absolute = try std.Io.Dir.path.resolve(arena, &.{ cwd, path });
    const dir = std.Io.Dir.path.dirname(absolute) orelse absolute;
    const file_name = std.Io.Dir.path.basename(absolute);
    const stem = if (std.mem.endsWith(u8, file_name, ".json")) file_name[0 .. file_name.len - ".json".len] else file_name;
    return checkFile(arena, dir, file_name, stem, path);
}

fn checkFile(arena: std.mem.Allocator, dir: []const u8, file_name: []const u8, stem: []const u8, shown_as: []const u8) LoadError!FileCheck {
    var result: FileCheck = .{ .file = shown_as, .report = .{ .arena = arena } };
    switch (try readThemeFileNamed(arena, dir, file_name, stem, .{ .report = &result.report })) {
        .theme => |theme| result.light = theme.light,
        .absent => result.problem = .missing_file,
        .broken => |failure| switch (failure.problem) {
            // The report says where the file is wrong, when it says
            // anything; else the loader's reason is the error.
            .not_json, .not_a_theme => if (result.report.errorCount() == 0) {
                result.problem = failure.problem;
            },
            else => |problem| result.problem = problem,
        },
    }
    return result;
}

pub const max_theme_name_bytes = 64;

/// Whether `name` can name a theme file under ~/.fx/themes: 1 to 64 letters,
/// digits, `-`, `_`, or `.`, and not `.` or `..`.
pub fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_theme_name_bytes) return false;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

/// What a theme file is, as the catalog lists it.
pub const Inspection = union(enum) {
    /// It loads, as a theme for a light terminal or a dark one.
    light: bool,
    broken: Failure,
    absent,
};

/// Reads and checks `<name>.json` in `dir_path`, keeping nothing of it.
pub fn inspectFile(gpa: std.mem.Allocator, dir_path: []const u8, name: []const u8) error{OutOfMemory}!Inspection {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const read = readThemeFile(scratch.allocator(), dir_path, name, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .broken = .{ .problem = .not_a_theme } },
    };
    return switch (read) {
        .theme => |theme| .{ .light = theme.light },
        .broken => |failure| .{ .broken = failure },
        .absent => .absent,
    };
}

const FileRead = union(enum) {
    theme: shared_theme.Theme,
    absent,
    broken: Failure,

    fn failed(problem: Problem) FileRead {
        return .{ .broken = .{ .problem = problem } };
    }
};

/// Reads `<name>.json` in `dir_path`, following symlinks so a person can keep
/// theme files in another folder.
fn readThemeFile(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8, options: shared_theme.ParseOptions) LoadError!FileRead {
    if (!validThemeName(name)) return .absent;
    const file_name = try alloc.print("{s}.json", .{name});
    defer alloc.free(file_name);
    return readThemeFileNamed(alloc, dir_path, file_name, name, options);
}

/// `readThemeFile` for the file `file_name` in `dir_path`, loaded as the
/// theme `name`.
fn readThemeFileNamed(alloc: std.mem.Allocator, dir_path: []const u8, file_name: []const u8, name: []const u8, options: shared_theme.ParseOptions) LoadError!FileRead {
    if (options.report) |report| report.file = try profileDisplayPath(report.arena, dir_path, file_name);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch return .absent;
    defer dir.close(io_mod.getIo());
    var file = io_mod.openExistingReadOnlyRegularFile(dir, file_name, .follow) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => if (dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false })) |_|
            FileRead.failed(.dangling_link)
        else |_|
            .absent,
        // Not a regular file, or a link that loops.
        error.DurablePathUnsafe, error.IsDir, error.SymLinkLoop => FileRead.failed(.not_a_file),
        else => FileRead.failed(.unreadable),
    };
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return FileRead.failed(.unreadable);
    if (stat.size > shared_theme.max_theme_bytes) return FileRead.failed(.too_large);
    // `readFileToEnd` refuses a file of exactly its limit, and a theme of
    // exactly `max_theme_bytes` is allowed.
    const bytes = io_mod.readFileToEnd(alloc, &file, shared_theme.max_theme_bytes + 1) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => FileRead.failed(.too_large),
        else => FileRead.failed(.unreadable),
    };
    defer alloc.free(bytes);
    if (!try std.json.validate(alloc, bytes)) {
        // The report says where; the problem alone says only that it is not JSON.
        if (options.report != null) _ = parseNamed(alloc, bytes, name, options) catch {};
        return FileRead.failed(.not_json);
    }
    // One parse, always with a report, so a file that fails says where
    // without a second parse. A caller with no report gets one of its own
    // that lasts only for this read.
    var own_arena: std.heap.ArenaAllocator = .init(alloc);
    defer own_arena.deinit();
    var own_report: shared_theme.Report = .{ .arena = own_arena.allocator() };
    var reported = options;
    if (reported.report == null) reported.report = &own_report;
    const theme = parseNamed(alloc, bytes, name, reported) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .broken = .{ .problem = .not_a_theme, .detail = .firstError(reported.report.?) } },
    };
    return .{ .theme = theme };
}

/// Parses a theme loaded as `name`. A theme without "name", such as a named
/// theme fx ships, would keep its builtin base's name and pass for that
/// builtin, so a light/dark flip would not retint its colors.
fn parseNamed(alloc: std.mem.Allocator, bytes: []const u8, name: []const u8, options: shared_theme.ParseOptions) LoadError!shared_theme.Theme {
    var theme = try shared_theme.parse(alloc, bytes, options);
    if (std.mem.eql(u8, theme.name, shared_theme.builtin(theme.light).name)) theme.name = try alloc.dupe(u8, name);
    return theme;
}

test "a check reads the file for the terminal's mode, the sibling included" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/pair-dark.json", .data = "{\"type\":\"dark\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/pair-light.json", .data = "{\"type\": \"light\", \"colors\": " });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    try std.testing.expect(try check(alloc, "pair-dark", false) == .loads);
    // A light terminal reads pair-light.json for pair-dark, and it is broken.
    const light = try check(alloc, "pair-dark", true);
    try std.testing.expect(light == .broken);
    try std.testing.expectEqual(Problem.not_json, light.broken.problem);
}

test "named themes are found by exact name and load without a theme file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("dotmatrix", shared_theme.namedTheme("dotmatrix").?.name);
    try std.testing.expect(shared_theme.namedTheme("DOTMATRIX") == null);
    try std.testing.expect(shared_theme.namedTheme("fx-dark") == null);
    for ([_]bool{ false, true }) |light| {
        const theme = (try resolveNamed(arena.allocator(), "dotmatrix", light, .{})).loaded().?;
        try std.testing.expectEqual(light, theme.light);
        // Named, so a light/dark flip treats it as a theme of its own, not fx's.
        try std.testing.expectEqualStrings("dotmatrix", theme.name);
    }
}

test "a named theme fx ships follows the terminal's mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |light| {
        const theme = (try resolveNamed(arena.allocator(), "beige", light, .{})).loaded().?;
        try std.testing.expectEqual(light, theme.light);
    }
}

test "a theme name is 1 to 64 file-name-safe bytes and never a path" {
    for ([_][]const u8{ "", "../escape", "a/b", "..", ".", text_utils.repeat("x", 65) }) |name| {
        try std.testing.expect(!validThemeName(name));
    }
    for ([_][]const u8{ "geist", "cursor-dark", "GitHub_Light", "v1.2", text_utils.repeat("x", 64) }) |name| {
        try std.testing.expect(validThemeName(name));
    }
    for (shared_theme.named_themes) |named| try std.testing.expect(validThemeName(named.name));
}

test "siblingName maps variant suffixes for terminal-mode swaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectEqualStrings("cursor-light", (try siblingName(alloc, "cursor-dark", true)).?);
    try std.testing.expectEqualStrings("cursor-dark", (try siblingName(alloc, "cursor-light", false)).?);
    try std.testing.expectEqualStrings("GitHub_Dark", (try siblingName(alloc, "GitHub_Light", false)).?);
    // Already on the wanted variant, or no recognizable suffix.
    try std.testing.expect((try siblingName(alloc, "cursor-dark", false)) == null);
    try std.testing.expect((try siblingName(alloc, "monokai", true)) == null);
    try std.testing.expect((try siblingName(alloc, "-dark", true)) == null);
}

test "a pinned source finds each name's own source as /theme switches between them" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/userdark.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}" });

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    for ([_][]const u8{ "geist", "userdark" }) |name| try std.testing.expect(try check(alloc, name, false) == .loads);
    for ([_][]const u8{ "missing", "../userdark", "" }) |name| try std.testing.expect(try check(alloc, name, false) == .missing);
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/half.json", .data = "{" });
    try std.testing.expectEqual(Problem.not_json, (try check(alloc, "half", false)).broken.problem);

    var source: PinnedSource = .{};
    defer source.deinit(arena);
    const geist_hint = (try resolveShipped(arena, "geist", false, .{})).loaded().?.hint_style;
    const steps = [_]struct { name: []const u8, hint: []const u8 }{
        .{ .name = "geist", .hint = geist_hint },
        .{ .name = "userdark", .hint = "\x1b[38;2;16;16;16m" },
        .{ .name = "geist", .hint = geist_hint },
        .{ .name = "userdark", .hint = "\x1b[38;2;16;16;16m" },
    };
    for (steps) |step| {
        const theme = (try source.resolve(arena, arena, step.name, false, .{})).loaded() orelse return error.TestExpectedTheme;
        try std.testing.expectEqualStrings(step.hint, theme.hint_style);
    }
}

test "a theme file that does not load says why, and never falls through to a theme of the same name" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes/folder.json");
    const theme_json = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/kept.json", .data = theme_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/half.json", .data = "{ \"type\": \"dark\", \"colors\": " });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/list.json", .data = "[1, 2]" });
    // A broken file of a name fx ships is still the person's own theme.
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/geist.json", .data = "{" });
    const big = try arena.alloc(u8, shared_theme.max_theme_bytes + 1);
    @memset(big, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/big.json", .data = big });
    // A theme of exactly the limit loads.
    const edge = big[0..shared_theme.max_theme_bytes];
    @memcpy(edge[0..theme_json.len], theme_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/edge.json", .data = edge });
    try tmp.dir.symLink(io, "kept.json", "themes/linked.json", .{});
    try tmp.dir.symLink(io, "loop-b.json", "themes/loop-a.json", .{});
    try tmp.dir.symLink(io, "loop-a.json", "themes/loop-b.json", .{});
    try tmp.dir.symLink(io, "gone.json", "themes/dangling.json", .{});
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "themes");

    const cases = [_]struct { name: []const u8, problem: ?Problem }{
        .{ .name = "half", .problem = .not_json },
        .{ .name = "list", .problem = .not_a_theme },
        .{ .name = "big", .problem = .too_large },
        .{ .name = "edge", .problem = null },
        .{ .name = "folder", .problem = .not_a_file },
        .{ .name = "loop-a", .problem = .not_a_file },
        .{ .name = "dangling", .problem = .dangling_link },
        .{ .name = "geist", .problem = .not_json },
        .{ .name = "linked", .problem = null },
    };
    for (cases) |case| {
        var src: PinnedSource = .{};
        defer src.deinit(arena);
        // Twice: a live flip reads the source the first lookup found.
        for (0..2) |_| {
            const resolved = try src.resolveIn(arena, arena, user_dir, case.name, false, .{ .truecolor = true });
            if (case.problem) |problem| {
                try std.testing.expectEqual(problem, resolved.broken.problem);
                try std.testing.expectEqualStrings(case.name, resolved.broken.file());
            } else {
                try std.testing.expectEqualStrings("\x1b[38;2;16;16;16m", resolved.loaded().?.hint_style);
            }
        }
    }
    var src: PinnedSource = .{};
    defer src.deinit(arena);
    try std.testing.expect(try src.resolveIn(arena, arena, user_dir, "nowhere", false, .{}) == .missing);
    try std.testing.expect(try src.resolveIn(arena, arena, user_dir, "../kept", false, .{}) == .missing);
}

test "the person's own theme file that links elsewhere still loads" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "folder");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/real.json", .data = "{\"type\":\"dark\"}" });
    try tmp.dir.symLink(io, "../outside/real.json", "folder/linked.json", .{});
    const folder = try io_mod.dirRealpathAlloc(arena, tmp.dir, "folder");
    try std.testing.expect((try resolveFromDir(arena, folder, "linked", false, .{})).loaded() != null);
    try std.testing.expect((try inspectFile(std.testing.allocator, folder, "linked")) == .light);
}

test "a broken sibling file is named, so a light terminal says which file to fix" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/cursor-dark.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/cursor-light.json", .data = "{\"type\":" });
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "themes");
    var src: PinnedSource = .{};
    defer src.deinit(arena);
    try std.testing.expect((try src.resolveIn(arena, arena, user_dir, "cursor-dark", false, .{})).loaded() != null);
    const light = try src.resolveIn(arena, arena, user_dir, "cursor-dark", true, .{});
    try std.testing.expectEqual(Problem.not_json, light.broken.problem);
    try std.testing.expectEqualStrings("cursor-light", light.broken.file());
}

test "a theme file with its own background shows in a terminal of either mode, and its type is the mode" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/xmas.json", .data = "{\"type\":\"dark\",\"background\":\"#0b3d0b\",\"colors\":{\"hint\":\"#c8102e\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/plain.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#c8102e\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/holly-dark.json", .data = "{\"type\":\"dark\",\"background\":\"#0b3d0b\",\"colors\":{\"hint\":\"#101010\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/holly-light.json", .data = "{\"type\":\"light\",\"background\":\"#f4f0e0\",\"colors\":{\"hint\":\"#202020\"}}" });
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "themes");
    var src: PinnedSource = .{};
    defer src.deinit(arena);

    for ([_]bool{ false, true }) |terminal_light| {
        const xmas = (try src.resolveIn(arena, arena, user_dir, "xmas", terminal_light, .{})).loaded() orelse return error.TestExpectedTheme;
        try std.testing.expect(!xmas.light);
    }
    // Without a background, a file for the other mode still gives way to fx's own theme.
    try std.testing.expect((try src.resolveIn(arena, arena, user_dir, "plain", true, .{})) == .other_mode);
    // A pair still picks the file for the terminal's mode.
    const light = (try src.resolveIn(arena, arena, user_dir, "holly-dark", true, .{})).loaded().?;
    try std.testing.expect(light.light);
    const dark = (try src.resolveIn(arena, arena, user_dir, "holly-light", false, .{})).loaded().?;
    try std.testing.expect(!dark.light);
}

test "a theme file fx can't read carries the parser's first error, for every notice that names it" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/xmas.json", .data = "{\"type\":\"dark\",\"colors\":{\"statusLine\":\"#f00\",\"divider\":\"red\"}}" });
    const user_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "themes");
    var src: PinnedSource = .{};
    defer src.deinit(arena);
    // Loaded with no report, as startup, /theme, and fx ask load it.
    const found = try src.resolveIn(arena, arena, user_dir, "xmas", false, .{});
    try std.testing.expectEqual(Problem.not_a_theme, found.broken.problem);
    const detail = found.broken.detail.text().?;
    try std.testing.expect(std.mem.startsWith(u8, detail, "colors.divider \"red\" is not a color"));
}

test "a resolved theme says which source the loader read it from" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "user-themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "user-themes/geist.json", .data = "{\"type\":\"dark\"}" });
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const user_dir = try std.Io.Dir.path.join(arena, &.{ root, "user-themes" });

    const Case = struct { name: []const u8, user: ?[]const u8, want: @FieldType(Found, "source") };
    const cases = [_]Case{
        // The person's file of a shipped theme's name is the person's own.
        .{ .name = "geist", .user = user_dir, .want = .file },
        .{ .name = "geist", .user = null, .want = .shipped },
        .{ .name = "nope", .user = user_dir, .want = .none },
    };
    for (cases) |case| {
        var src: PinnedSource = .{};
        defer src.deinit(arena);
        const found = foundFrom(&src, try src.resolveIn(arena, arena, case.user, case.name, false, .{}));
        try std.testing.expectEqual(case.want, found.source);
    }
}
