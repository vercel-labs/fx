//! Tool images drawn in the transcript, for terminals that take the Kitty
//! graphics protocol with Unicode placeholders (kitty and Ghostty).
//!
//! fx paints from a grid of cells, so an image cannot ride in a frame's
//! bytes. The transcript instead holds rows of placeholder cells, U+10EEEE,
//! whose foreground color names an image, and the terminal draws that image
//! over them wherever they scroll. The image itself reaches the terminal as
//! one short escape that names a file (`writeTransmit`), written between
//! frames like a title, so no frame ever carries image bytes.
//!
//! The terminal reads the file itself, so the images show only where the
//! terminal runs on fx's machine: not over ssh, and not inside a multiplexer,
//! which takes the escape for itself. They show only once the terminal
//! answered the image query (`image_protocol.zig`).

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const tool_image_display = @import("../../core/images/tool_image_display.zig");
const types = @import("../../core/shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Environment = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    kitty_window_id: ?[]const u8 = null,
    tmux: ?[]const u8 = null,
    sty: ?[]const u8 = null,
    zellij: ?[]const u8 = null,
    ssh_connection: ?[]const u8 = null,
    ssh_tty: ?[]const u8 = null,
};

/// Whether the terminal fx runs in names itself kitty or Ghostty, so fx
/// asks it whether it draws images. The name can be inherited from the
/// terminal that started this one, so only the terminal's answer turns
/// images on (`image_protocol.zig`).
pub fn supported() bool {
    if (comptime builtin.target.cpu.arch.isWasm()) return false;
    return supportedFor(.{
        .term = io_mod.getenv("TERM"),
        .term_program = io_mod.getenv("TERM_PROGRAM"),
        .kitty_window_id = io_mod.getenv("KITTY_WINDOW_ID"),
        .tmux = io_mod.getenv("TMUX"),
        .sty = io_mod.getenv("STY"),
        .zellij = io_mod.getenv("ZELLIJ"),
        .ssh_connection = io_mod.getenv("SSH_CONNECTION"),
        .ssh_tty = io_mod.getenv("SSH_TTY"),
    });
}

/// `supported` for the given environment values. It names the terminals
/// known to draw placeholder cells and fails closed for every other, since a
/// terminal that does not would show the rows as blank or unknown characters.
pub fn supportedFor(env: Environment) bool {
    if (env.term) |term| {
        if (std.mem.eql(u8, term, "dumb")) return false;
        if (std.mem.startsWith(u8, term, "tmux") or std.mem.startsWith(u8, term, "screen")) return false;
    }
    if (nonEmpty(env.tmux) or nonEmpty(env.sty) or nonEmpty(env.zellij)) return false;
    // The terminal is on another machine and cannot read fx's files.
    if (nonEmpty(env.ssh_connection) or nonEmpty(env.ssh_tty)) return false;
    // kitty sets TERM=xterm-kitty for its children and never sets
    // TERM_PROGRAM, and the terminals that do set TERM_PROGRAM set their own
    // TERM, so xterm-kitty means kitty whatever TERM_PROGRAM says
    // (`terminal_progress.zig` isKitty).
    if (eqlIgnoreCase(env.term, "xterm-kitty")) return true;
    // A terminal that sets TERM_PROGRAM names itself, so decide by it alone:
    // KITTY_WINDOW_ID and TERM can be left over from the terminal that
    // started it.
    if (nonEmpty(env.term_program)) {
        return eqlIgnoreCase(env.term_program, "ghostty") or eqlIgnoreCase(env.term_program, "kitty");
    }
    if (nonEmpty(env.kitty_window_id)) return true;
    return eqlIgnoreCase(env.term, "xterm-ghostty");
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |text| text.len > 0 else false;
}

fn eqlIgnoreCase(value: ?[]const u8, expected: []const u8) bool {
    return if (value) |text| std.ascii.eqlIgnoreCase(text, expected) else false;
}

/// The cells one image takes in the transcript.
pub const Placement = struct {
    /// The Kitty image id, which the cells' foreground color spells: its
    /// three bytes are the color's red, green, and blue.
    id: u24,
    cols: u16,
    rows: u16,
};

/// The widest an image draws, in cells.
const max_cols: u16 = 72;
/// The tallest an image draws: one row for each row mark.
const max_rows: u16 = row_marks.len;
/// A cell is taken as this many pixels wide, so a small image takes about
/// the cells it would at its own size and is not drawn many times larger.
const cell_width_px: u32 = 10;
/// Room for one image's escape: its fixed part and a path of the longest
/// length a file has, in base64.
pub const max_transmit_bytes = 96 + (std.Io.Dir.max_path_bytes + 2) / 3 * 4;
/// The most images a screen keeps for the terminal: as many as have a file
/// (RULES D8). The oldest goes first; its rows stay in the transcript, and the
/// terminal draws them for as long as it keeps the image.
const max_screen_images: usize = tool_image_display.max_images;

/// Kitty's row and column diacritics, in its order (kitty's
/// `rowcolumn-diacritics.txt`), as far as fx counts them as zero-width
/// (`display_width`, U+0300..U+036F). A cell's mark names its row; its
/// column follows from the cell to its left.
const row_marks = [_][]const u8{
    "\u{0305}", "\u{030D}", "\u{030E}", "\u{0310}", "\u{0312}", "\u{033D}", "\u{033E}", "\u{033F}", "\u{0346}", "\u{034A}",
    "\u{034B}", "\u{034C}", "\u{0350}", "\u{0351}", "\u{0352}", "\u{0357}", "\u{035B}", "\u{0363}", "\u{0364}", "\u{0365}",
    "\u{0366}", "\u{0367}", "\u{0368}", "\u{0369}", "\u{036A}", "\u{036B}", "\u{036C}", "\u{036D}", "\u{036E}", "\u{036F}",
};
const placeholder = "\u{10EEEE}";

/// The cells `view` draws in. The terminal fits the image inside them and
/// keeps its shape, so the box only has to be close: a cell is taken as
/// twice as tall as it is wide.
pub fn placementFor(view: types.ToolImageView) Placement {
    return placementWithId(view, imageId(view.path, 0));
}

fn placementWithId(view: types.ToolImageView, id: u24) Placement {
    const w: u64 = @max(view.width_px, 1);
    const h: u64 = @max(view.height_px, 1);
    var cols: u64 = std.math.clamp(@divCeil(w, cell_width_px), 1, max_cols);
    var rows: u64 = @max(1, (cols * h + w) / (2 * w));
    if (rows > max_rows) {
        rows = max_rows;
        cols = std.math.clamp((rows * 2 * w + h / 2) / h, 1, max_cols);
    }
    return .{ .id = id, .cols = @intCast(cols), .rows = @intCast(rows) };
}

/// An id for the image at `path`, the same each time for the same `salt`.
/// A file's name is the hash of its data (`tool_image_display`), so one
/// image has one path. `Screen.show` raises `salt` when two images on a
/// screen would share an id.
fn imageId(path: []const u8, salt: u64) u24 {
    const hash = std.hash.Wyhash.hash(salt, path);
    // No color byte is 0, so the id is never 0, which Kitty takes as none.
    const r: u24 = 1 + @as(u24, @intCast(hash % 255));
    const g: u24 = 1 + @as(u24, @intCast((hash >> 8) % 255));
    const b: u24 = 1 + @as(u24, @intCast((hash >> 16) % 255));
    return (r << 16) | (g << 8) | b;
}

/// Writes the rows of placeholder cells that show `placement`, each after
/// `indent` and ending in a newline.
pub fn writePlaceholderRows(writer: *std.Io.Writer, indent: []const u8, placement: Placement) std.Io.Writer.Error!void {
    for (row_marks[0..@min(placement.rows, row_marks.len)]) |mark| {
        try writer.writeAll("\x1b[0m");
        try writer.writeAll(indent);
        try writer.print("\x1b[38;2;{d};{d};{d}m", .{
            (placement.id >> 16) & 0xff,
            (placement.id >> 8) & 0xff,
            placement.id & 0xff,
        });
        for (0..placement.cols) |_| {
            try writer.writeAll(placeholder);
            try writer.writeAll(mark);
        }
        try writer.writeAll("\x1b[0m\n");
    }
}

/// The images one physical screen shows, and which of them the terminal is
/// still owed. A terminal keeps images for each screen apart, and drops the
/// alternate screen's when fx leaves it, so every change of screen owes
/// them all again (`screenChanged`).
pub const Screen = struct {
    images: std.ArrayList(Image) = .empty,

    pub const Image = struct {
        /// The image's file. Owned.
        path: []u8,
        placement: Placement,
        /// The terminal has not had the image on the screen fx draws on.
        /// The one tty writer clears it once the escape is written or
        /// queued (`TranscriptRuntime.writeOwedImages`).
        owed: bool = true,
    };

    pub fn deinit(self: *Screen, alloc: Allocator) void {
        for (self.images.items) |image| alloc.free(image.path);
        self.images.deinit(alloc);
        self.* = .{};
    }

    /// Keeps `view` for the terminal and returns its cells. The same image
    /// shown again keeps its first cells and is not owed twice. Each image
    /// on the screen has an id of its own.
    pub fn show(self: *Screen, alloc: Allocator, view: types.ToolImageView) Allocator.Error!Placement {
        for (self.images.items) |image| {
            if (std.mem.eql(u8, image.path, view.path)) return image.placement;
        }
        var salt: u64 = 0;
        while (self.holdsId(imageId(view.path, salt))) salt += 1;
        const placement = placementWithId(view, imageId(view.path, salt));
        const path = try alloc.dupe(u8, view.path);
        errdefer alloc.free(path);
        try self.images.ensureUnusedCapacity(alloc, 1);
        if (self.images.items.len >= max_screen_images) alloc.free(self.images.orderedRemove(0).path);
        self.images.appendAssumeCapacity(.{ .path = path, .placement = placement });
        return placement;
    }

    fn holdsId(self: *const Screen, id: u24) bool {
        for (self.images.items) |image| {
            if (image.placement.id == id) return true;
        }
        return false;
    }

    /// The screen fx draws on changed, so the terminal is owed every image.
    pub fn screenChanged(self: *Screen) void {
        for (self.images.items) |*image| image.owed = true;
    }

    pub fn hasOwed(self: *const Screen) bool {
        for (self.images.items) |image| {
            if (image.owed) return true;
        }
        return false;
    }
};

/// One image, given by file name (`t=f`) as a PNG (`f=100`), with a virtual
/// placement (`U=1`) of its cells, which the placeholder cells draw.
/// `q=2` keeps the terminal from answering.
pub fn writeTransmit(writer: *std.Io.Writer, path: []const u8, placement: Placement) std.Io.Writer.Error!void {
    try writer.print("\x1b_Ga=T,U=1,q=2,f=100,t=f,i={d},c={d},r={d};", .{ placement.id, placement.cols, placement.rows });
    try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, path);
    try writer.writeAll("\x1b\\");
}

test "only a local kitty or Ghostty draws tool images" {
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty", .term_program = "ghostty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "ghostty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-kitty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-kitty", .term_program = "Apple_Terminal" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .kitty_window_id = "3" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "kitty" }));

    try std.testing.expect(!supportedFor(.{}));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "iTerm.app" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "Apple_Terminal" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "vscode" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "WezTerm" }));
    try std.testing.expect(!supportedFor(.{ .term = "dumb", .term_program = "ghostty" }));
    // A terminal started from kitty or Ghostty keeps their variables and names itself.
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .kitty_window_id = "3", .term_program = "Apple_Terminal" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .kitty_window_id = "3", .term_program = "vscode" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .term_program = "vscode" }));
    // A multiplexer takes the escape for itself.
    try std.testing.expect(!supportedFor(.{ .term = "tmux-256color", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .tmux = "/tmp/tmux-1/default,1,0" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .zellij = "0" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .sty = "1.pts-0" }));
    // Over ssh the terminal cannot read fx's files.
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .ssh_connection = "10.0.0.1 1 10.0.0.2 22" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .ssh_tty = "/dev/pts/0" }));
}

test "an image's cells keep its shape within the limits" {
    const wide = placementFor(.{ .path = "/t/a.png", .width_px = 1200, .height_px = 675 });
    try std.testing.expectEqual(@as(u16, 72), wide.cols);
    try std.testing.expectEqual(@as(u16, 20), wide.rows);
    const tall = placementFor(.{ .path = "/t/b.png", .width_px = 600, .height_px = 2400 });
    try std.testing.expectEqual(max_rows, tall.rows);
    try std.testing.expectEqual(@as(u16, 15), tall.cols);
    const small = placementFor(.{ .path = "/t/c.png", .width_px = 40, .height_px = 40 });
    try std.testing.expectEqual(@as(u16, 4), small.cols);
    try std.testing.expectEqual(@as(u16, 2), small.rows);
    const sliver = placementFor(.{ .path = "/t/d.png", .width_px = 4000, .height_px = 1 });
    try std.testing.expectEqual(@as(u16, 72), sliver.cols);
    try std.testing.expectEqual(@as(u16, 1), sliver.rows);
}

test "an image's id is the same each time and no byte of it is zero" {
    const first = imageId("/t/a.png", 0);
    try std.testing.expectEqual(first, imageId("/t/a.png", 0));
    try std.testing.expect(first != imageId("/t/b.png", 0));
    try std.testing.expect(first != imageId("/t/a.png", 1));
    for ([_][]const u8{ "/t/a.png", "/t/b.png", "", "x" }) |path| {
        const id = imageId(path, 0);
        try std.testing.expect((id >> 16) & 0xff != 0 and (id >> 8) & 0xff != 0 and id & 0xff != 0);
    }
}

test "placeholder rows name the image in their color and the row in their mark" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writePlaceholderRows(&out.writer, "  ", .{ .id = 0x102030, .cols = 2, .rows = 2 });
    try std.testing.expectEqualStrings(
        "\x1b[0m  \x1b[38;2;16;32;48m\u{10EEEE}\u{0305}\u{10EEEE}\u{0305}\x1b[0m\n" ++
            "\x1b[0m  \x1b[38;2;16;32;48m\u{10EEEE}\u{030D}\u{10EEEE}\u{030D}\x1b[0m\n",
        out.written(),
    );
}

test "a screen owes each image once, and again after the screen changes" {
    const alloc = std.testing.allocator;
    var screen: Screen = .{};
    defer screen.deinit(alloc);
    try std.testing.expect(!screen.hasOwed());

    const view: types.ToolImageView = .{ .path = "/tmp/a.png", .width_px = 30, .height_px = 40 };
    const placement = try screen.show(alloc, view);
    try std.testing.expectEqual(placement, try screen.show(alloc, view));
    try std.testing.expectEqual(@as(usize, 1), screen.images.items.len);
    try std.testing.expect(screen.hasOwed());

    var buf: [max_transmit_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeTransmit(&writer, screen.images.items[0].path, placement);
    var want_buf: [128]u8 = undefined;
    const want = try std.mem.print(&want_buf, "\x1b_Ga=T,U=1,q=2,f=100,t=f,i={d},c=3,r=2;L3RtcC9hLnBuZw==\x1b\\", .{placement.id});
    try std.testing.expectEqualStrings(want, writer.buffered());

    screen.images.items[0].owed = false;
    try std.testing.expect(!screen.hasOwed());
    screen.screenChanged();
    try std.testing.expect(screen.hasOwed());
}

test "an image whose id another image on the screen has takes another id" {
    const alloc = std.testing.allocator;
    var screen: Screen = .{};
    defer screen.deinit(alloc);
    const view: types.ToolImageView = .{ .path = "/tmp/b.png", .width_px = 10, .height_px = 10 };
    // Another image already has the id `view` would take.
    try screen.images.append(alloc, .{
        .path = try alloc.dupe(u8, "/tmp/a.png"),
        .placement = .{ .id = imageId(view.path, 0), .cols = 1, .rows = 1 },
    });
    const placement = try screen.show(alloc, view);
    try std.testing.expectEqual(imageId(view.path, 1), placement.id);
    try std.testing.expect(placement.id != screen.images.items[0].placement.id);
    // Shown again, it keeps the id it took.
    try std.testing.expectEqual(placement, try screen.show(alloc, view));
}

test "a screen keeps a bounded number of images, newest last" {
    const alloc = std.testing.allocator;
    var screen: Screen = .{};
    defer screen.deinit(alloc);
    var path_buf: [32]u8 = undefined;
    var index: usize = 0;
    while (index < max_screen_images + 3) : (index += 1) {
        const path = try std.mem.print(&path_buf, "/tmp/{d}.png", .{index});
        _ = try screen.show(alloc, .{ .path = path, .width_px = 10, .height_px = 10 });
    }
    try std.testing.expectEqual(max_screen_images, screen.images.items.len);
    try std.testing.expectEqualStrings("/tmp/3.png", screen.images.items[0].path);
    // No two images on the screen share an id, or the terminal would draw one for both.
    for (screen.images.items, 0..) |image, at| {
        for (screen.images.items[at + 1 ..]) |other| try std.testing.expect(image.placement.id != other.placement.id);
    }
}

test "a failed allocation while showing an image leaves the screen as it was" {
    try std.testing.checkAllAllocationFailures(@import("../../core/shared/testing_allocator.zig").no_resize, struct {
        fn run(alloc: Allocator) !void {
            var screen: Screen = .{};
            defer screen.deinit(alloc);
            _ = try screen.show(alloc, .{ .path = "/tmp/a.png", .width_px = 10, .height_px = 10 });
            _ = try screen.show(alloc, .{ .path = "/tmp/b.png", .width_px = 10, .height_px = 10 });
        }
    }.run, .{});
}
