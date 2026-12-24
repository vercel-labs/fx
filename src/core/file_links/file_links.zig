const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const vt = @import("../terminal/engine.zig");
const io = @import("../shared/io.zig");
const pathing = @import("../workspace/pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const collections = @import("../shared/collections.zig");
const Allocator = std.mem.Allocator;

/// Extensions of files that macOS runs, installs, or follows when one is
/// opened, so a Cmd+click on a link to one would act on it.
const runnable_extensions = [_][]const u8{
    ".app",     ".command", ".tool",   ".terminal", ".workflow",    ".action",
    ".pkg",     ".mpkg",    ".scpt",   ".scptd",    ".applescript", ".jar",
    ".fileloc", ".inetloc", ".webloc", ".prefpane", ".saver",       ".kext",
};

/// Whether a link may open `name`. A file with no extension can be a
/// program, which opens in Terminal and runs, and the transcript cannot tell
/// which files are programs, so only a file whose extension is not a
/// runnable kind gets a link.
pub fn linkOpensSafely(name: []const u8) bool {
    const extension = std.Io.Dir.path.extension(name);
    if (extension.len == 0) return false;
    for (runnable_extensions) |runnable| if (std.ascii.eqlIgnoreCase(extension, runnable)) return false;
    return true;
}

fn writeFileUrlPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try writer.writeByte(byte);
        } else {
            const hex = "0123456789ABCDEF";
            try writer.writeAll(&[_]u8{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
}

pub const AddressBuffer = [vt.max_string_bytes]u8;

/// Returns the encoded file URI in buf, without a location.
pub fn address(buf: *AddressBuffer, absolute: []const u8) ?[]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll("file://") catch return null;
    writeFileUrlPath(&out, absolute) catch return null;
    return if (vt.linkFits("", out.buffered())) out.buffered() else null;
}

const Location = struct {
    path: []const u8,
    line: ?u32 = null,
    column: ?u32 = null,
    end: ?u32 = null,

    fn fragment(self: Location, buf: *[40]u8, range_supported: bool) ?[]const u8 {
        const line = self.line orelse return "";
        if (range_supported) {
            if (self.end) |end| return fmt_rt.bufPrint(buf, "#{d}:1-{d}.1", .{ line, end }) catch null;
        }
        if (self.column) |col| return fmt_rt.bufPrint(buf, "#{d}:{d}", .{ line, col }) catch null;
        return fmt_rt.bufPrint(buf, "#{d}", .{line}) catch null;
    }
};

fn positive(text: []const u8) ?u32 {
    for (text) |b| if (!std.ascii.isDigit(b)) return null;
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n > 0) n else null;
}

fn withoutL(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "L")) text[1..] else text;
}

fn location(url: []const u8) Location {
    const path = if (std.ascii.startsWithIgnoreCase(url, "file:///")) url["file://".len..] else url;
    const plain = Location{ .path = path };
    if (std.mem.findScalarLast(u8, path, '#')) |hash| {
        const suffix = withoutL(path[hash + 1 ..]);
        const name = path[0..hash];
        if (std.mem.findScalar(u8, suffix, '-')) |dash| {
            const line = positive(suffix[0..dash]) orelse return plain;
            const end = positive(withoutL(suffix[dash + 1 ..])) orelse return plain;
            if (end >= line) return .{ .path = name, .line = line, .end = end };
        } else if (std.mem.findAny(u8, suffix, ":C")) |colon| {
            if (positive(suffix[0..colon])) |line| return .{ .path = name, .line = line, .column = positive(suffix[colon + 1 ..]) orelse return plain };
        } else if (positive(suffix)) |line| return .{ .path = name, .line = line };
    }
    const last = std.mem.findScalarLast(u8, path, ':') orelse return plain;
    const n = positive(path[last + 1 ..]) orelse return plain;
    if (std.mem.findScalarLast(u8, path[0..last], ':')) |colon| {
        if (positive(path[colon + 1 .. last])) |line| return .{ .path = path[0..colon], .line = line, .column = n };
    }
    return .{ .path = path[0..last], .line = n };
}

pub fn web(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "http://");
}

fn resolve(alloc: Allocator, root: []const u8, encoded: []const u8, buf: *AddressBuffer) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = std.Uri.percentDecodeInPlace(scratch.dupe(u8, encoded) catch return null);
    if (!text_utils.isLinkAddressText(path) or std.mem.findAny(u8, path, "?:\\") != null or std.mem.startsWith(u8, path, "//")) return null;
    if (!std.mem.eql(u8, path, std.mem.trim(u8, path, " \t")) or std.mem.find(u8, path, "…") != null) return null;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    if (std.Io.Dir.path.isAbsolute(path) and !pathing.pathInside(root, path)) return null;
    if (!linkOpensSafely(std.Io.Dir.path.basename(path))) return null;
    const real = pathing.resolveWorkspacePath(scratch, root, path, .existing) catch return null;
    if (!linkOpensSafely(std.Io.Dir.path.basename(real)) or !text_utils.isLinkAddressText(real)) return null;
    const stat = io.statFile(.cwd(), real, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file or stat.permissions.toMode() & 0o111 != 0) return null;
    return address(buf, real);
}

/// Owned by one stream or history load. A miss during paint never starts I/O.
pub const Targets = struct {
    const max_destinations = 512;
    range_supported: bool = false,
    entries: collections.StringArrayMap(?[]const u8) = .empty,

    pub fn deinit(self: *Targets, alloc: Allocator) void {
        for (self.entries.keys(), self.entries.values()) |key, value| {
            alloc.free(key);
            if (value) |uri| alloc.free(uri);
        }
        self.entries.deinit(alloc);
        self.* = .{};
    }

    /// The path is shared by all references to a file. Append only the
    /// coordinates of this occurrence, and include the OSC id in the limit.
    pub fn get(self: *const Targets, url: []const u8, params: []const u8, buf: *AddressBuffer) ?[]const u8 {
        const target = location(url);
        const base = (self.entries.get(target.path) orelse return null) orelse return null;
        var fragment_buf: [40]u8 = undefined;
        const fragment = target.fragment(&fragment_buf, self.range_supported) orelse return null;
        const uri = if (fragment.len == 0) base else fmt_rt.bufPrint(buf, "{s}{s}", .{ base, fragment }) catch return null;
        return if (vt.linkFits(params, uri)) uri else null;
    }

    pub fn prepare(self: *Targets, alloc: Allocator, root: []const u8, url: []const u8) void {
        if (comptime @import("../hosts/target.zig").is_wasm) return;
        if (!std.Io.Dir.path.isAbsolute(root) or web(url) or self.entries.count() >= max_destinations) return;
        const path = location(url).path;
        if (self.entries.contains(path)) return;
        // VS Code reads a dotted range end. Other terminals can use the
        // start without parsing that syntax (iTerm2 rejects the whole range).
        if (self.entries.count() == 0) self.range_supported = std.ascii.eqlIgnoreCase(io.getenv("TERM_PROGRAM") orelse "", "vscode");
        const key = alloc.dupe(u8, path) catch return;
        self.entries.put(alloc, key, null) catch {
            alloc.free(key);
            return;
        };
        var buf: [vt.max_string_bytes]u8 = undefined;
        const uri = resolve(alloc, root, path, &buf) orelse return;
        self.entries.getPtr(key).?.* = alloc.dupe(u8, uri) catch return;
    }
};

test "file links separate locations from literal path characters" {
    var buf: [40]u8 = undefined;
    const cases = [_][3][]const u8{
        .{ "a.ts#L899", "a.ts", "#899" },
        .{ "a.ts:42:8", "a.ts", "#42:8" },
        .{ "a.ts#L42C8", "a.ts", "#42:8" },
        .{ "a.ts#42:8", "a.ts", "#42:8" },
        .{ "a.ts#L42-L58", "a.ts", "#42:1-58.1" },
        .{ "a#b.ts", "a#b.ts", "" },
        .{ "a.ts#L0", "a.ts#L0", "" },
        .{ "a.ts#L4294967296", "a.ts#L4294967296", "" },
        .{ "a.ts#L58-L42", "a.ts#L58-L42", "" },
    };
    for (cases) |case| {
        const target = location(case[0]);
        try std.testing.expectEqualStrings(case[1], target.path);
        try std.testing.expectEqualStrings(case[2], target.fragment(&buf, true).?);
    }
    try std.testing.expectEqualStrings("#42", location("a.ts#L42-L58").fragment(&buf, false).?);
}

test "file link addresses escape path bytes only and fit the terminal including link parameters" {
    var buf: [vt.max_string_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("file:///a%20%23%25%C3%A9.ts", address(&buf, "/a #%é.ts").?);
    const path: [vt.max_string_bytes - "8;;file://".len + 1]u8 = @splat('/');
    try std.testing.expect(address(&buf, path[0 .. path.len - 1]) != null);
    try std.testing.expect(address(&buf, &path) == null);
}

fn fuzzLocation(_: void, smith: *std.testing.Smith) !void {
    var input: [256]u8 = undefined;
    const url = input[0..smith.slice(&input)];
    const target = location(url);
    const path = if (std.ascii.startsWithIgnoreCase(url, "file:///")) url[7..] else url;
    try std.testing.expect(std.mem.startsWith(u8, path, target.path));
    var buf: [40]u8 = undefined;
    const fragment = target.fragment(&buf, true) orelse return error.InvalidLocation;
    try std.testing.expect((fragment.len == 0) == (target.path.len == path.len));
    for (fragment) |b| try std.testing.expect(std.ascii.isDigit(b) or std.mem.findScalar(u8, "#:-.", b) != null);
}

test "file link location fragments contain only numeric coordinates on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzLocation, .{
        .corpus = &(@import("fuzz_seed").slices(.{ "", "a#L42-L58", "a:42:8", "#L4294967296", "a#L1C8" }) ++ @import("fuzz_corpus").file_link_location.*),
    });
}
