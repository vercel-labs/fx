//! `fx replay <tape>` implementation.
//!
//! This module keeps tape parsing and virtual-terminal replay isolated from
//! the top-level CLI dispatch.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const output_contracts = @import("../output/output_contracts.zig");
const record_tape = @import("../workspace/record_tape.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const vt_emulator = @import("../terminal/engine.zig");
const terminal_contracts = @import("../terminal/contracts.zig");

const Allocator = std.mem.Allocator;

const Options = struct {
    path: []const u8 = "",
    frames: bool = false,
    json: bool = false,
    cells: bool = false,
    golden_path: ?[]const u8 = null,
    frames_dir: ?[]const u8 = null,
};

const Error = error{
    MissingTapePath,
    TooManyArgs,
    UnknownFlag,
    MissingGoldenPath,
    MissingFramesDirPath,
    CellsWithoutFinalScreen,
} || std.mem.Allocator.Error;

const ReplayFlag = enum { frames, golden, frames_dir, json, cells };
const replay_flag_ids = cli_flags.idTable(ReplayFlag, builtin_commands.replay_options);

fn parseArgs(args: []const [:0]const u8) Error!Options {
    var opts: Options = .{};
    var positional_seen = false;
    var parser: cli_flags.Parser = .init(builtin_commands.replay_options, args);
    while (parser.next() catch return flagError(parser.failure.?)) |item| switch (item) {
        .positional => |arg| {
            if (positional_seen) return Error.TooManyArgs;
            opts.path = arg;
            positional_seen = true;
        },
        .option => |match| switch (replay_flag_ids[match.index].?) {
            .frames => opts.frames = true,
            .json => opts.json = true,
            .cells => opts.cells = true,
            .golden => opts.golden_path = match.value.?,
            .frames_dir => opts.frames_dir = match.value.?,
        },
    };
    if (!positional_seen) return Error.MissingTapePath;
    // `--cells` formats the final screen, which `--frames` and `--json` do
    // not print.
    if (opts.cells and (opts.frames or opts.json)) return Error.CellsWithoutFinalScreen;
    return opts;
}

fn flagError(failure: cli_flags.Failure) Error {
    return switch (failure) {
        .missing_value => |flag| if (std.mem.eql(u8, flag, "--golden"))
            Error.MissingGoldenPath
        else
            Error.MissingFramesDirPath,
        else => Error.UnknownFlag,
    };
}

pub fn run(alloc: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var output: ProcessOutput = .{};
    return runWithOutput(alloc, args, &output);
}

/// The grid a replay draws on, at the tape's own size. The caller owns it.
fn replayGrid(alloc: Allocator, cols: u16, rows: u16) !vt_emulator.Grid {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    // A tape holds what fx wrote to a terminal: an older fx, or a program in
    // a hosted terminal, can write a link longer than the engine reads, which
    // a terminal draws unlinked, so the replay does too instead of failing.
    grid.over_limit = .drop;
    return grid;
}

/// Bytes a replay's grid does not read, which `over_limit = .drop` does not
/// cover: a control sequence with more parameters or intermediate bytes than
/// the engine reads, or a synchronized update longer than it buffers.
const RefusedBytes = error{ TooManyCsiParameters, TooManyCsiIntermediates, SynchronizedUpdateTooLarge };

/// What one tape frame did to a replay's grid (`applyFrame`).
const AppliedFrame = union(enum) {
    /// The grid drew the frame's bytes.
    stdout,
    /// The grid took the frame's size.
    resized,
    /// The grid does not take the frame's size, so the replay ends there.
    refused_size: struct { cols: u16, rows: u16 },
    /// The grid does not read the frame's bytes, so the replay ends there.
    refused_bytes: RefusedBytes,
    /// Nothing the grid draws: a marker, typed input, an interrupt, a kind
    /// this fx does not know, or a resize too short to hold a size.
    none,
};

/// Applies one tape frame to a replay's grid. `runWithOutput` and the
/// replay fuzz target both replay through it.
fn applyFrame(grid: *vt_emulator.Grid, frame: record_tape.ReplayFrame) !AppliedFrame {
    switch (frame.kind) {
        .stdout => {
            grid.feed(frame.payload) catch |err| switch (err) {
                error.TooManyCsiParameters, error.TooManyCsiIntermediates, error.SynchronizedUpdateTooLarge => |refused| return .{ .refused_bytes = refused },
                else => return err,
            };
            return .stdout;
        },
        .resize => {
            if (frame.payload.len < 4) return .none;
            const cols = std.mem.readInt(u16, frame.payload[0..2], .little);
            const rows = std.mem.readInt(u16, frame.payload[2..4], .little);
            grid.resize(cols, rows) catch |err| switch (err) {
                error.InvalidGridSize => return .{ .refused_size = .{ .cols = cols, .rows = rows } },
                else => return err,
            };
            return .resized;
        },
        .marker, .stdin, .sigint => return .none,
        _ => return .none,
    }
}

fn runWithOutput(alloc: Allocator, args: []const [:0]const u8, output: anytype) !u8 {
    @branchHint(.cold);
    const opts = parseArgs(args) catch |err| {
        return replyParseError(alloc, output, err, argsContainJson(args));
    };

    debug_trace.configureFromEnv(alloc, ".");
    defer debug_trace.shutdown();
    debug_trace.logf("render", "replay_start json={s} frames={s} golden={s} frames_dir={s}", .{
        if (opts.json) "true" else "false",
        if (opts.frames) "true" else "false",
        if (opts.golden_path != null) "true" else "false",
        if (opts.frames_dir != null) "true" else "false",
    });

    const file = std.Io.Dir.cwd().openFile(io_mod.getIo(), opts.path, .{}) catch |err| {
        return replyFormattedError(alloc, output, opts.json, @errorName(err), 512, "fx replay: cannot open {s}: {s}\n", .{ opts.path, @errorName(err) }, "fx replay: open failed\n");
    };
    var file_mut = file;
    defer file_mut.close(io_mod.getIo());

    const bytes = io_mod.readFileToEnd(alloc, &file_mut, 64 * 1024 * 1024) catch |err| {
        return replyFormattedError(alloc, output, opts.json, @errorName(err), 256, "fx replay: read failed: {s}\n", .{@errorName(err)}, "fx replay: read failed\n");
    };
    defer alloc.free(bytes);

    var parser = record_tape.Parser.init(bytes) catch |err| {
        return replyFormattedError(alloc, output, opts.json, @errorName(err), 256, "fx replay: bad tape: {s}\n", .{@errorName(err)}, "fx replay: bad tape\n");
    };
    debug_trace.logf("render", "replay_header cols={d} rows={d} version_bytes={d}", .{
        parser.header.cols,
        parser.header.rows,
        parser.header.version.len,
    });

    var summary: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&summary);

    var grid = replayGrid(alloc, parser.header.cols, parser.header.rows) catch |err| switch (err) {
        error.InvalidGridSize => return replyUnreplayableSize(alloc, output, opts.json, parser.header.cols, parser.header.rows, null),
        else => return err,
    };
    defer grid.deinit();

    if (opts.json) {
        try fmt_rt.print(
            &summary.writer,
            "{{\"cols\":{d},\"rows\":{d},\"epoch_ms\":{d},\"version\":",
            .{ parser.header.cols, parser.header.rows, parser.header.epoch_ms },
        );
        try text_utils.writeJsonCompact(parser.header.version, &summary.writer);
        try summary.writer.writeAll(",\"frames\":[");
    }

    var frame_count: usize = 0;
    var resize_count: usize = 0;
    var stdout_bytes: usize = 0;
    var first_json_frame = true;
    var elapsed_ms: i64 = 0;
    var markers: std.ArrayList([]const u8) = .empty;
    defer markers.deinit(alloc);
    var ignored_incomplete_tail = false;

    if (opts.frames_dir) |dir| {
        prepareFramesDir(alloc, dir) catch |err| {
            return replyFormattedError(alloc, output, opts.json, @errorName(err), 512, "fx replay: cannot prepare frames dir {s}: {s}\n", .{ dir, @errorName(err) }, "fx replay: cannot prepare frames dir\n");
        };
    }

    while (true) {
        const maybe_frame = parser.next() catch |err| switch (err) {
            error.TruncatedFrameHeader, error.TruncatedFramePayload => {
                ignored_incomplete_tail = true;
                break;
            },
        };
        const frame = maybe_frame orelse break;
        frame_count += 1;
        elapsed_ms += frame.delta_ms;

        switch (try applyFrame(&grid, frame)) {
            .stdout => stdout_bytes += frame.payload.len,
            .resized => resize_count += 1,
            .refused_size => |size| return replyUnreplayableSize(alloc, output, opts.json, size.cols, size.rows, frame_count),
            .refused_bytes => |refused| return replyRefusedBytes(alloc, output, opts.json, refused, frame_count),
            .none => if (frame.kind == .marker) try markers.append(alloc, frame.payload),
        }

        if (opts.json) {
            if (!first_json_frame) try summary.writer.writeAll(",");
            first_json_frame = false;
            try fmt_rt.print(&summary.writer, "{{\"delta_ms\":{d},\"kind\":", .{frame.delta_ms});
            try text_utils.writeJsonCompact(frameKindName(frame.kind), &summary.writer);
            try fmt_rt.print(&summary.writer, ",\"len\":{d}}}", .{frame.payload.len});
        }

        if (opts.frames and frame.kind != .marker) {
            const header_text = try fmt_rt.allocPrint(alloc, "\n--- frame {d} ({s}, +{d}ms) ---\n", .{ frame_count, frameKindName(frame.kind), frame.delta_ms });
            defer alloc.free(header_text);
            try output.writeStdout(header_text);
            var snapshot: std.ArrayList(u8) = .empty;
            defer snapshot.deinit(alloc);
            try grid.snapshot(&snapshot);
            try output.writeStdout(snapshot.items);
        }

        if (opts.frames_dir) |dir| {
            writeFrameArtifacts(alloc, dir, frame_count, frame, elapsed_ms, grid, markers.items) catch |err| {
                return replyFormattedError(alloc, output, opts.json, @errorName(err), 512, "fx replay: cannot write frame artifacts to {s}: {s}\n", .{ dir, @errorName(err) }, "fx replay: cannot write frame artifacts\n");
            };
        }
    }
    debug_trace.logf("frame_diff", "replay_complete frames={d} resizes={d} stdout_bytes={d}", .{
        frame_count,
        resize_count,
        stdout_bytes,
    });

    if (opts.json) {
        try fmt_rt.print(
            &summary.writer,
            "],\"frame_count\":{d},\"resize_count\":{d},\"stdout_bytes\":{d}}}\n",
            .{ frame_count, resize_count, stdout_bytes },
        );
        try output.writeStdout(summary.written());
    }
    if (ignored_incomplete_tail) {
        try output.writeStderr("fx replay: ignored incomplete final tape frame\n");
    }

    if (opts.frames_dir) |dir| {
        writeFramesManifest(alloc, dir, parser.header, frame_count, resize_count, stdout_bytes) catch |err| {
            return replyFormattedError(alloc, output, opts.json, @errorName(err), 512, "fx replay: cannot write frames manifest to {s}: {s}\n", .{ dir, @errorName(err) }, "fx replay: cannot write frames manifest\n");
        };
    }

    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(alloc);
    var cells: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&cells);
    if (opts.cells) try writeCells(grid, &cells.writer) else try grid.snapshot(&snapshot);
    const final = if (opts.cells) cells.written() else snapshot.items;

    if (opts.golden_path) |out_path| {
        var out_file = std.Io.Dir.cwd().createFile(io_mod.getIo(), out_path, .{ .truncate = true }) catch |err| {
            return replyFormattedError(alloc, output, opts.json, @errorName(err), 256, "fx replay: cannot write {s}: {s}\n", .{ out_path, @errorName(err) }, "fx replay: write failed\n");
        };
        defer out_file.close(io_mod.getIo());
        try out_file.writeStreamingAll(io_mod.getIo(), final);
        return 0;
    }

    if (!opts.frames and !opts.json) {
        try output.writeStdout(final);
    }
    return 0;
}

/// Writes the final screen for `--cells` as one JSON line: its size, the
/// cursor, the terminal modes, and each row's text with the runs of cells
/// that carry a style or a link. Rows and columns count from 0; a run's `col`
/// and `width` count cells, so a wide character takes two.
fn writeCells(grid: vt_emulator.Grid, out: *std.Io.Writer) !void {
    try out.print(
        "{{\"cols\":{d},\"rows\":{d},\"cursor\":{{\"row\":{d},\"col\":{d},\"visible\":{}}}",
        .{ grid.cols, grid.rows, grid.cursor_row - 1, grid.cursor_col - 1, grid.cursor_visible },
    );
    try out.print(
        ",\"modes\":{{\"alternate_screen\":{},\"autowrap\":{},\"bracketed_paste\":{},\"mouse_tracking\":{},\"focus_tracking\":{},\"application_cursor_keys\":{},\"keyboard_protocol\":{},\"synchronized_updates\":{}}}",
        .{
            grid.saved_normal_screen != null,
            grid.autowrap,
            grid.bracketed_paste,
            grid.mouse_modes != 0,
            grid.focus_tracking,
            grid.application_cursor_keys,
            grid.keyboard_protocol,
            grid.sync_active,
        },
    );
    try out.writeAll(",\"lines\":[");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(grid.alloc);
    var row: u16 = 1;
    while (row <= grid.rows) : (row += 1) {
        if (row > 1) try out.writeByte(',');
        text.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &text);
        try out.writeAll("{\"text\":");
        try text_utils.writeJsonCompact(text.items, out);
        try out.writeAll(",\"runs\":[");
        try writeStyledRuns(grid, row, out);
        try out.writeAll("]}");
    }
    try out.writeAll("]}\n");
}

/// Writes the runs of `row` whose cells carry a style or a link, each with
/// the text its cells show.
fn writeStyledRuns(grid: vt_emulator.Grid, row: u16, out: *std.Io.Writer) !void {
    var styled: StyledRun = .{ .grid = grid, .out = out };
    defer styled.text.deinit(grid.alloc);
    var col: u16 = 1;
    while (col <= grid.cols) : (col += 1) {
        const cell = grid.cellAt(row, col).?;
        if (cell.width == 0) continue;
        if (styled.width > 0 and !styled.style.eql(cell.style)) try styled.flush();
        if (cell.style.eql(.{})) continue;
        try styled.add(col - 1, cell);
    }
    if (styled.width > 0) try styled.flush();
}

/// One run of cells with the same style that `writeStyledRuns` is building.
const StyledRun = struct {
    grid: vt_emulator.Grid,
    out: *std.Io.Writer,
    style: vt_emulator.Style = .{},
    col: u16 = 0,
    width: u16 = 0,
    text: std.ArrayList(u8) = .empty,
    written: usize = 0,

    fn add(self: *StyledRun, col: u16, cell: vt_emulator.Cell) !void {
        if (self.width == 0) {
            self.style = cell.style;
            self.col = col;
        }
        self.width += cell.width;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(if (cell.codepoint == 0) ' ' else cell.codepoint, &buf) catch 1;
        try self.text.appendSlice(self.grid.alloc, buf[0..len]);
        if (self.grid.combiningSuffix(cell.combining_suffix_id)) |suffix| try self.text.appendSlice(self.grid.alloc, suffix);
    }

    fn flush(self: *StyledRun) !void {
        if (self.written > 0) try self.out.writeByte(',');
        self.written += 1;
        try writeRun(self.grid, self.col, self.width, self.text.items, self.style, self.out);
        self.width = 0;
        self.text.clearRetainingCapacity();
    }
};

fn writeRun(grid: vt_emulator.Grid, col: u16, width: u16, text: []const u8, style: vt_emulator.Style, out: *std.Io.Writer) !void {
    try fmt_rt.print(out, "{{\"col\":{d},\"width\":{d},\"text\":", .{ col, width });
    try text_utils.writeJsonCompact(text, out);
    try writeColor(out, "fg", style.fg);
    try writeColor(out, "bg", style.bg);
    const flags = style.flags;
    inline for (.{ .{ "bold", flags.bold }, .{ "faint", flags.dim }, .{ "italic", flags.italic }, .{ "underline", flags.underline }, .{ "inverse", flags.reverse }, .{ "strikethrough", flags.strike } }) |flag| {
        if (flag[1]) try out.writeAll(",\"" ++ flag[0] ++ "\":true");
    }
    if (grid.hyperlinkUrl(style.hyperlink_id)) |url| {
        try out.writeAll(",\"link\":");
        try text_utils.writeJsonCompact(url, out);
    }
    try out.writeByte('}');
}

fn writeColor(out: *std.Io.Writer, comptime name: []const u8, color: vt_emulator.Color) !void {
    switch (color) {
        .default => {},
        .indexed => |index| try fmt_rt.print(out, ",\"" ++ name ++ "\":{d}", .{index}),
        .rgb => |rgb| try fmt_rt.print(out, ",\"" ++ name ++ "\":\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ rgb.r, rgb.g, rgb.b }),
    }
}

fn frameKindName(kind: record_tape.Kind) []const u8 {
    const raw = @backingInt(kind);
    const kind_info = @typeInfo(record_tape.Kind).@"enum";
    inline for (kind_info.field_names, kind_info.field_values) |field_name, field_value| {
        if (raw == field_value) return field_name;
    }
    return "unknown";
}

fn prepareFramesDir(alloc: Allocator, root: []const u8) !void {
    try io_mod.makeDirRecursive(root);
    const frames_path = try std.Io.Dir.path.join(alloc, &.{ root, "frames" });
    defer alloc.free(frames_path);
    try io_mod.makeDirRecursive(frames_path);
}

fn writeFrameArtifacts(
    alloc: Allocator,
    root: []const u8,
    index: usize,
    frame: record_tape.ReplayFrame,
    elapsed_ms: i64,
    grid: vt_emulator.Grid,
    markers: []const []const u8,
) !void {
    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(alloc);
    try grid.snapshot(&snapshot);

    const stem = try fmt_rt.allocPrint(alloc, "{d:0>4}", .{index});
    defer alloc.free(stem);
    const json_name = try fmt_rt.allocPrint(alloc, "{s}.json", .{stem});
    defer alloc.free(json_name);
    const grid_name = try fmt_rt.allocPrint(alloc, "{s}.grid.txt", .{stem});
    defer alloc.free(grid_name);
    const json_path = try std.Io.Dir.path.join(alloc, &.{ root, "frames", json_name });
    defer alloc.free(json_path);
    const grid_path = try std.Io.Dir.path.join(alloc, &.{ root, "frames", grid_name });
    defer alloc.free(grid_path);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    try fmt_rt.print(
        &out.writer,
        "{{\"index\":{d},\"delta_ms\":{d},\"elapsed_ms\":{d},\"kind\":",
        .{ index, frame.delta_ms, elapsed_ms },
    );
    try text_utils.writeJsonCompact(frameKindName(frame.kind), &out.writer);
    try fmt_rt.print(
        &out.writer,
        ",\"payload_len\":{d},\"size\":{{\"cols\":{d},\"rows\":{d}}},\"cursor\":{{\"row\":{d},\"col\":{d},\"visible\":{s}}},\"footer_candidates\":",
        .{
            frame.payload.len,
            grid.cols,
            grid.rows,
            grid.cursor_row,
            grid.cursor_col,
            if (grid.cursor_visible) "true" else "false",
        },
    );
    try writeFooterCandidates(&out.writer, alloc, snapshot.items);
    try out.writer.writeAll(",\"visible_markers\":");
    try writeVisibleMarkers(&out.writer, snapshot.items, markers);
    try out.writer.writeAll("}\n");

    try writeFile(json_path, out.written());
    try writeFile(grid_path, snapshot.items);
}

fn writeFramesManifest(
    alloc: Allocator,
    root: []const u8,
    header: record_tape.ReplayHeader,
    frame_count: usize,
    resize_count: usize,
    stdout_bytes: usize,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    try fmt_rt.print(
        &out.writer,
        "{{\"cols\":{d},\"rows\":{d},\"epoch_ms\":{d},\"version\":",
        .{ header.cols, header.rows, header.epoch_ms },
    );
    try text_utils.writeJsonCompact(header.version, &out.writer);
    try fmt_rt.print(
        &out.writer,
        ",\"frame_count\":{d},\"resize_count\":{d},\"stdout_bytes\":{d},\"frames_dir\":\"frames\"}}\n",
        .{ frame_count, resize_count, stdout_bytes },
    );

    const manifest_path = try std.Io.Dir.path.join(alloc, &.{ root, "manifest.json" });
    defer alloc.free(manifest_path);
    try writeFile(manifest_path, out.written());
}

fn writeFooterCandidates(writer: anytype, alloc: Allocator, snapshot: []const u8) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);

    var it = std.mem.splitScalar(u8, snapshot, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try lines.append(alloc, line);
    }

    try writer.writeByte('[');
    var first = true;
    for (lines.items, 0..) |line, i| {
        if (!isInputSnapshotRow(line)) continue;
        if (i == 0 or i + 1 >= lines.items.len) continue;
        if (!isDividerSnapshotRow(lines.items[i - 1]) or !isDividerSnapshotRow(lines.items[i + 1])) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try fmt_rt.print(
            writer,
            "{{\"top_divider\":{d},\"input\":{d},\"bottom_divider\":{d}}}",
            .{ i, i + 1, i + 2 },
        );
    }
    try writer.writeByte(']');
}

fn writeVisibleMarkers(writer: anytype, snapshot: []const u8, markers: []const []const u8) !void {
    try writer.writeByte('[');
    var first = true;
    for (markers) |marker| {
        if (marker.len == 0) continue;
        if (std.mem.find(u8, snapshot, marker) == null) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try text_utils.writeJsonCompact(marker, writer);
    }
    try writer.writeByte(']');
}

fn isInputSnapshotRow(line: []const u8) bool {
    const text = trimSnapshotFrame(line);
    return std.mem.startsWith(u8, text, "❯") or
        std.mem.startsWith(u8, text, ">") or
        (std.mem.startsWith(u8, text, "[") and std.mem.find(u8, text, "] ❯") != null) or
        (std.mem.startsWith(u8, text, "[") and std.mem.find(u8, text, "] >") != null);
}

fn isDividerSnapshotRow(line: []const u8) bool {
    const text = trimSnapshotFrame(line);
    return std.mem.find(u8, text, "──") != null or
        std.mem.find(u8, text, "━━") != null or
        std.mem.find(u8, text, "══") != null;
}

fn trimSnapshotFrame(line: []const u8) []const u8 {
    if (line.len >= 2 and line[0] == '|' and line[line.len - 1] == '|') {
        return std.mem.trimEnd(u8, line[1 .. line.len - 1], " ");
    }
    return std.mem.trimEnd(u8, line, " ");
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    const zio = io_mod.getIo();
    var file = if (std.Io.Dir.path.isAbsolute(path))
        try std.Io.Dir.createFileAbsolute(zio, path, .{ .truncate = true })
    else
        try std.Io.Dir.cwd().createFile(zio, path, .{ .truncate = true });
    defer file.close(zio);
    try file.writeStreamingAll(zio, bytes);
}

fn replyFormattedError(
    alloc: Allocator,
    output: anytype,
    json: bool,
    code: []const u8,
    comptime buffer_len: usize,
    comptime fmt: []const u8,
    args: anytype,
    fallback: []const u8,
) !u8 {
    var buf: [buffer_len]u8 = undefined;
    const msg = fmt_rt.bufPrint(&buf, fmt, args) catch fallback;
    return replyError(alloc, output, json, code, msg);
}

/// Refuses a tape that names a terminal no grid holds. fx records only sizes
/// its grids hold, so fx did not write such a tape whole. `frame` is the
/// resize frame that names the size, or null for the tape's header.
fn replyUnreplayableSize(alloc: Allocator, output: anytype, json: bool, cols: u16, rows: u16, frame: ?usize) !u8 {
    const empty = cols == 0 or rows == 0;
    const code = if (empty) "InvalidGridSize" else "TerminalTooLarge";
    const limits = if (empty) "at least 1 row and 1 column" else terminal_contracts.grid_limits_text;
    const fallback = "fx replay: bad tape: its terminal size\n";
    if (frame) |index| {
        return replyFormattedError(alloc, output, json, code, 512, "fx replay: bad tape: frame {d} resizes its terminal to {d} columns by {d} rows, and fx replays {s}.\n", .{ index, cols, rows, limits }, fallback);
    }
    return replyFormattedError(alloc, output, json, code, 512, "fx replay: bad tape: its terminal is {d} columns by {d} rows, and fx replays {s}.\n", .{ cols, rows, limits }, fallback);
}

/// Refuses a tape whose frame `frame` holds bytes a replay's grid does not
/// read (`RefusedBytes`).
fn replyRefusedBytes(alloc: Allocator, output: anytype, json: bool, refused: RefusedBytes, frame: usize) !u8 {
    const what = switch (refused) {
        error.TooManyCsiParameters => "a control sequence with more parameters than fx reads",
        error.TooManyCsiIntermediates => "a control sequence with more intermediate bytes than fx reads",
        error.SynchronizedUpdateTooLarge => "a synchronized update longer than fx buffers",
    };
    return replyFormattedError(alloc, output, json, @errorName(refused), 256, "fx replay: bad tape: frame {d} writes {s}.\n", .{ frame, what }, "fx replay: bad tape: a frame it cannot read\n");
}

fn replyError(
    alloc: Allocator,
    output: anytype,
    json: bool,
    code: []const u8,
    message: []const u8,
) !u8 {
    if (!json) {
        output.writeStderr(message) catch |err| {
            if (err == error.TerminalHungUp or err == error.TerminalInputClosed or err == error.OutputReaderGone) {
                return err;
            }
        };
        return 1;
    }
    const rendered = try (output_contracts.CommandFailureSnapshot{
        .kind = "replay",
        .message = std.mem.trimEnd(u8, message, "\r\n"),
        .code = code,
    }).renderJson(alloc);
    defer alloc.free(rendered);
    output.writeStdout(rendered) catch |err| {
        if (err == error.TerminalHungUp or err == error.TerminalInputClosed or err == error.OutputReaderGone) {
            return err;
        }
        return 1;
    };
    output.writeStdout("\n") catch |err| {
        if (err == error.TerminalHungUp or err == error.TerminalInputClosed or err == error.OutputReaderGone) {
            return err;
        }
        return 1;
    };
    return 1;
}

fn replyParseError(
    alloc: Allocator,
    output: anytype,
    err: Error,
    json: bool,
) !u8 {
    const msg = switch (err) {
        Error.MissingTapePath => "fx replay: missing tape path\nusage: fx replay <tape> [--frames] [--json] [--cells] [--golden <path>] [--frames-dir <path>]\n",
        Error.TooManyArgs => "fx replay: too many positional arguments\n",
        Error.UnknownFlag => "fx replay: unknown flag\n",
        Error.MissingGoldenPath => "fx replay: --golden requires a path\n",
        Error.MissingFramesDirPath => "fx replay: --frames-dir requires a path\n",
        Error.CellsWithoutFinalScreen => "fx replay: --cells formats the final screen, which --frames and --json do not print\n",
        else => "fx replay: argument error\n",
    };
    _ = try replyError(alloc, output, json, @errorName(err), msg);
    return output_contracts.usage_exit_code;
}

fn argsContainJson(args: []const [:0]const u8) bool {
    return cli_flags.hasJsonFlag(.init(builtin_commands.replay_options, args));
}

const ProcessOutput = struct {
    fn classifyWriteError(fd: std.posix.fd_t, err: anyerror) anyerror {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
        return err;
    }

    fn writeStdout(_: *@This(), text: []const u8) !void {
        std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
            return classifyWriteError(std.posix.STDOUT_FILENO, err);
        };
    }

    fn writeStderr(_: *@This(), text: []const u8) !void {
        std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text) catch |err| {
            return classifyWriteError(std.posix.STDERR_FILENO, err);
        };
    }
};

const CaptureOutput = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn init(alloc: Allocator) CaptureOutput {
        return .{
            .stdout = .init(alloc),
            .stderr = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }

    fn writeStdout(self: *@This(), text: []const u8) !void {
        try self.stdout.writer.writeAll(text);
    }

    fn writeStderr(self: *@This(), text: []const u8) !void {
        try self.stderr.writer.writeAll(text);
    }
};

fn buildTape(alloc: Allocator, cols: u16, rows: u16, version: []const u8, frames: []const TestFrame) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    try out.writer.writeAll(record_tape.magic);
    var header: [2 + 2 + 8 + 1]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], cols, .little);
    std.mem.writeInt(u16, header[2..4], rows, .little);
    std.mem.writeInt(i64, header[4..12], 123456789, .little);
    header[12] = @intCast(@min(version.len, @as(usize, 255)));
    try out.writer.writeAll(&header);
    try out.writer.writeAll(version[0..@min(version.len, 255)]);

    for (frames) |frame| {
        var frame_header: [9]u8 = undefined;
        std.mem.writeInt(i32, frame_header[0..4], frame.delta_ms, .little);
        frame_header[4] = @backingInt(frame.kind);
        std.mem.writeInt(u32, frame_header[5..9], @intCast(frame.payload.len), .little);
        try out.writer.writeAll(&frame_header);
        try out.writer.writeAll(frame.payload);
    }

    return try out.toOwnedSlice();
}

const TestFrame = struct {
    delta_ms: i32,
    kind: record_tape.Kind,
    payload: []const u8,
};

fn resizePayload(cols: u16, rows: u16) [4]u8 {
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], cols, .little);
    std.mem.writeInt(u16, payload[2..4], rows, .little);
    return payload;
}

fn unknownKind(raw: u8) record_tape.Kind {
    return @fromBackingInt(@intCast(raw));
}

fn writeTestFile(path: []const u8, content: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn readTestFile(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

fn testPath(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, dir, ".");
    defer alloc.free(root);
    return std.Io.Dir.path.join(alloc, &.{ root, name });
}

fn runCaptured(alloc: Allocator, args: []const [:0]const u8, capture: *CaptureOutput) !u8 {
    return runWithOutput(alloc, args, capture);
}

const testing = std.testing;

test "parseArgs requires a positional tape path" {
    try testing.expectError(Error.MissingTapePath, parseArgs(&.{}));
    try testing.expectError(Error.MissingTapePath, parseArgs(&.{ "--frames", "--json" }));
    const opts = try parseArgs(&.{"tape.fxtape"});
    try testing.expectEqualStrings("tape.fxtape", opts.path);
    try testing.expect(!opts.frames);
}

test "parseArgs accepts supported flags" {
    const opts = try parseArgs(&.{ "--frames", "t.fxtape", "--json", "--golden", "out.txt", "--frames-dir", "frames-out" });
    try testing.expectEqualStrings("t.fxtape", opts.path);
    try testing.expect(opts.frames);
    try testing.expect(opts.json);
    try testing.expectEqualStrings("out.txt", opts.golden_path.?);
    try testing.expectEqualStrings("frames-out", opts.frames_dir.?);
}

test "parseArgs takes --cells only where the final screen prints" {
    try testing.expect((try parseArgs(&.{ "t.fxtape", "--cells" })).cells);
    try testing.expect((try parseArgs(&.{ "t.fxtape", "--cells", "--golden", "out.json" })).cells);
    try testing.expectError(Error.CellsWithoutFinalScreen, parseArgs(&.{ "t.fxtape", "--cells", "--json" }));
    try testing.expectError(Error.CellsWithoutFinalScreen, parseArgs(&.{ "t.fxtape", "--frames", "--cells" }));
}

test "cells mode prints the final screen's text, style runs, links, cursor, and modes" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "cells.fxtape");
    defer alloc.free(tape_path);
    const tape = try buildTape(alloc, 8, 3, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "a\x1b[1;31mbc\x1b[0m \x1b]8;;https://x.example\x1b\\li\x1b]8;;\x1b\\" },
        .{ .delta_ms = 0, .kind = .stdout, .payload = "\r\n\x1b[48;2;1;2;255m\xe4\xb8\x96\x1b[0m e\xcc\x81 \x1b[?2004h\x1b[?25l" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--cells" }, &capture));
    try testing.expectEqualStrings(
        "{\"cols\":8,\"rows\":3,\"cursor\":{\"row\":1,\"col\":5,\"visible\":false}," ++
            "\"modes\":{\"alternate_screen\":false,\"autowrap\":true,\"bracketed_paste\":true,\"mouse_tracking\":false,\"focus_tracking\":false,\"application_cursor_keys\":false,\"keyboard_protocol\":false,\"synchronized_updates\":false}," ++
            "\"lines\":[" ++
            "{\"text\":\"abc li\",\"runs\":[{\"col\":1,\"width\":2,\"text\":\"bc\",\"fg\":1,\"bold\":true},{\"col\":4,\"width\":2,\"text\":\"li\",\"link\":\"https://x.example\"}]}," ++
            "{\"text\":\"\xe4\xb8\x96 e\xcc\x81\",\"runs\":[{\"col\":0,\"width\":2,\"text\":\"\xe4\xb8\x96\",\"bg\":\"#0102ff\"}]}," ++
            "{\"text\":\"\",\"runs\":[]}]}\n",
        capture.stdout.written(),
    );
    try testing.expectEqualStrings("", capture.stderr.written());
}

test "cells mode reads a styled cell in the last column of the widest row a grid holds" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "wide.fxtape");
    defer alloc.free(tape_path);
    const cols = terminal_contracts.max_grid_side;
    const tape = try buildTape(alloc, cols, 1, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = std.fmt.comptimePrint("\x1b[{d}G\x1b[4mz\x1b[0m", .{cols}) },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{ tape_arg, "--cells" }, &capture));
    const expected_run = std.fmt.comptimePrint("\"runs\":[{{\"col\":{d},\"width\":1,\"text\":\"z\",\"underline\":true}}]", .{cols - 1});
    try testing.expect(std.mem.find(u8, capture.stdout.written(), expected_run) != null);
}

test "parseArgs rejects invalid forms" {
    try testing.expectError(Error.TooManyArgs, parseArgs(&.{ "a.fxtape", "b.fxtape" }));
    try testing.expectError(Error.UnknownFlag, parseArgs(&.{ "a.fxtape", "--unknown" }));
    try testing.expectError(Error.MissingGoldenPath, parseArgs(&.{ "a.fxtape", "--golden" }));
    try testing.expectError(Error.MissingFramesDirPath, parseArgs(&.{ "a.fxtape", "--frames-dir" }));
}

test "minimal stdout tape replays to final grid snapshot" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "stdout.fxtape");
    defer alloc.free(tape_path);

    const tape = try buildTape(alloc, 5, 2, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "hi" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{tape_arg}, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqualStrings("|hi   |\n|     |\n", capture.stdout.written());
    try testing.expectEqualStrings("", capture.stderr.written());
}

test "a tape with a link longer than the engine reads replays its text unlinked" {
    // Such a tape comes from an older fx or a program in a hosted terminal.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "long-link.fxtape");
    defer alloc.free(tape_path);
    const long_link = "\x1b]8;;https://example.com/" ++ text_utils.repeat("x", vt_emulator.max_string_bytes) ++ "\x1b\\";
    const tape = try buildTape(alloc, 5, 2, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "a" ++ long_link[0..2048] },
        .{ .delta_ms = 0, .kind = .stdout, .payload = long_link[2048..] ++ "b\x1b]8;;\x1b\\c" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const exit_code = try runCaptured(alloc, &.{tape_arg}, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqualStrings("|abc  |\n|     |\n", capture.stdout.written());
    try testing.expectEqualStrings("", capture.stderr.written());
}

test "frames mode prints non-marker frame snapshots only" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "frames.fxtape");
    defer alloc.free(tape_path);

    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 3, .kind = .marker, .payload = "ignored" },
        .{ .delta_ms = 7, .kind = .stdout, .payload = "ok" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--frames" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "\n--- frame 2 (stdout, +7ms) ---\n") != null);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "marker") == null);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "|ok  |\n") != null);
}

test "json summary reports frame resize and stdout metadata" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "summary.fxtape");
    defer alloc.free(tape_path);

    const resize = resizePayload(2, 2);
    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 1, .kind = .stdout, .payload = "ab" },
        .{ .delta_ms = 2, .kind = .resize, .payload = &resize },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--json" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "\"frame_count\":2") != null);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "\"resize_count\":1") != null);
    try testing.expect(std.mem.find(u8, capture.stdout.written(), "\"stdout_bytes\":2") != null);
}

test "json output escapes metadata strings" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "escape.fxtape");
    defer alloc.free(tape_path);

    const version = "v\"\\\n\t" ++ [_]u8{1};
    const tape = try buildTape(alloc, 3, 1, version, &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "x" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--json" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, capture.stdout.written(), " \t\r\n"), .{});
    defer parsed.deinit();
}

test "json output includes unknown frame metadata without altering grid" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "unknown-json.fxtape");
    defer alloc.free(tape_path);

    const tape = try buildTape(alloc, 3, 1, "vtest", &.{
        .{ .delta_ms = 5, .kind = unknownKind(200), .payload = "ignored" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--json" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, capture.stdout.written(), " \t\r\n"), .{});
    defer parsed.deinit();
    const frames = parsed.value.object.get("frames").?.array.items;
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqualStrings("unknown", frames[0].object.get("kind").?.string);
    try testing.expectEqualStrings("{\"cols\":3,\"rows\":1,\"epoch_ms\":123456789,\"version\":\"vtest\",\"frames\":[{\"delta_ms\":5,\"kind\":\"unknown\",\"len\":7}],\"frame_count\":1,\"resize_count\":0,\"stdout_bytes\":0}\n", capture.stdout.written());
}

test "json replay recovers an incomplete final frame through stderr" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "truncated-tail.fxtape");
    defer alloc.free(tape_path);
    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "ok" },
    });
    defer alloc.free(tape);

    var truncated: std.ArrayList(u8) = .empty;
    defer truncated.deinit(alloc);
    try truncated.appendSlice(alloc, tape);
    try truncated.appendSlice(alloc, &.{ 1, 2, 3 });
    try writeTestFile(tape_path, truncated.items);

    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--json" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, capture.stdout.written(), " \t\r\n"), .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("frame_count").?.integer);
    try testing.expectEqualStrings("fx replay: ignored incomplete final tape frame\n", capture.stderr.written());
}

test "frames mode prints unknown frame snapshots without trapping" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "unknown-frames.fxtape");
    defer alloc.free(tape_path);

    const tape = try buildTape(alloc, 3, 1, "vtest", &.{
        .{ .delta_ms = 8, .kind = unknownKind(201), .payload = "ignored" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--frames" }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqualStrings("\n--- frame 1 (unknown, +8ms) ---\n|   |\n", capture.stdout.written());
}

test "golden path writes final snapshot and suppresses final stdout" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "golden.fxtape");
    defer alloc.free(tape_path);
    const golden_path = try testPath(alloc, tmp.dir, "golden.txt");
    defer alloc.free(golden_path);

    const tape = try buildTape(alloc, 4, 1, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "ok" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);
    const golden_arg = try alloc.dupeSentinel(u8, golden_path, 0);
    defer alloc.free(golden_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--golden", golden_arg }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqualStrings("", capture.stdout.written());

    const golden = try readTestFile(alloc, golden_path);
    defer alloc.free(golden);
    try testing.expectEqualStrings("|ok  |\n", golden);
}

test "frames-dir writes manifest and per-frame grid artifacts" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "frames-dir.fxtape");
    defer alloc.free(tape_path);
    const frames_dir = try testPath(alloc, tmp.dir, "frames-dir-out");
    defer alloc.free(frames_dir);

    const resize = resizePayload(6, 2);
    const tape = try buildTape(alloc, 5, 2, "vtest", &.{
        .{ .delta_ms = 1, .kind = .stdout, .payload = "hello" },
        .{ .delta_ms = 2, .kind = .marker, .payload = "hello" },
        .{ .delta_ms = 3, .kind = .resize, .payload = &resize },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);
    const frames_dir_arg = try alloc.dupeSentinel(u8, frames_dir, 0);
    defer alloc.free(frames_dir_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{ tape_arg, "--frames-dir", frames_dir_arg }, &capture);
    try testing.expectEqual(@as(u8, 0), exit_code);

    const manifest_path = try std.Io.Dir.path.join(alloc, &.{ frames_dir, "manifest.json" });
    defer alloc.free(manifest_path);
    const frame_json_path = try std.Io.Dir.path.join(alloc, &.{ frames_dir, "frames", "0001.json" });
    defer alloc.free(frame_json_path);
    const frame_grid_path = try std.Io.Dir.path.join(alloc, &.{ frames_dir, "frames", "0001.grid.txt" });
    defer alloc.free(frame_grid_path);

    const manifest = try readTestFile(alloc, manifest_path);
    defer alloc.free(manifest);
    try testing.expect(std.mem.find(u8, manifest, "\"frame_count\":3") != null);
    try testing.expect(std.mem.find(u8, manifest, "\"resize_count\":1") != null);
    try testing.expect(std.mem.find(u8, manifest, "\"stdout_bytes\":5") != null);

    const frame_json = try readTestFile(alloc, frame_json_path);
    defer alloc.free(frame_json);
    try testing.expect(std.mem.find(u8, frame_json, "\"index\":1") != null);
    try testing.expect(std.mem.find(u8, frame_json, "\"kind\":\"stdout\"") != null);
    try testing.expect(std.mem.find(u8, frame_json, "\"cursor\"") != null);
    try testing.expect(std.mem.find(u8, frame_json, "\"footer_candidates\"") != null);
    try testing.expect(std.mem.find(u8, frame_json, "\"visible_markers\"") != null);

    const frame_grid = try readTestFile(alloc, frame_grid_path);
    defer alloc.free(frame_grid);
    try testing.expectEqualStrings("|hello|\n|     |\n", frame_grid);
}

test "run missing tape path returns current stderr" {
    const alloc = testing.allocator;
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{}, &capture);
    try testing.expectEqual(output_contracts.usage_exit_code, exit_code);
    try testing.expect(std.mem.startsWith(u8, capture.stderr.written(), "fx replay: missing tape path\n"));
}

test "json failures use stdout for missing arguments files and malformed tapes" {
    const alloc = std.testing.allocator;

    var missing_arg = CaptureOutput.init(alloc);
    defer missing_arg.deinit();
    try testing.expectEqual(
        output_contracts.usage_exit_code,
        try runCaptured(alloc, &.{"--json"}, &missing_arg),
    );
    try testing.expectEqual(@as(usize, 0), missing_arg.stderr.written().len);
    try testing.expect(std.mem.find(u8, missing_arg.stdout.written(), "\"code\":\"MissingTapePath\"") != null);

    var missing_file = CaptureOutput.init(alloc);
    defer missing_file.deinit();
    try testing.expectEqual(
        @as(u8, 1),
        try runCaptured(alloc, &.{ "/definitely/missing/fx-replay.fxtape", "--json" }, &missing_file),
    );
    try testing.expectEqual(@as(usize, 0), missing_file.stderr.written().len);
    var missing_json = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        std.mem.trim(u8, missing_file.stdout.written(), " \t\r\n"),
        .{},
    );
    defer missing_json.deinit();
    try testing.expectEqualStrings("replay", missing_json.value.object.get("kind").?.string);
    try testing.expectEqualStrings("FileNotFound", missing_json.value.object.get("code").?.string);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(alloc, tmp.dir, "bad-json.fxtape");
    defer alloc.free(path);
    try writeTestFile(path, "not a tape");
    const path_arg: [:0]u8 = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_arg);
    var malformed = CaptureOutput.init(alloc);
    defer malformed.deinit();
    try testing.expectEqual(
        @as(u8, 1),
        try runCaptured(alloc, &.{ path_arg, "--json" }, &malformed),
    );
    try testing.expectEqual(@as(usize, 0), malformed.stderr.written().len);
    var malformed_json = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        std.mem.trim(u8, malformed.stdout.written(), " \t\r\n"),
        .{},
    );
    defer malformed_json.deinit();
    try testing.expectEqualStrings("replay", malformed_json.value.object.get("kind").?.string);
}

test "run malformed tape returns bad tape stderr" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tape_path = try testPath(alloc, tmp.dir, "malformed.fxtape");
    defer alloc.free(tape_path);
    try writeTestFile(tape_path, "not a tape");
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const exit_code = try runCaptured(alloc, &.{tape_arg}, &capture);
    try testing.expectEqual(@as(u8, 1), exit_code);
    try testing.expect(std.mem.startsWith(u8, capture.stderr.written(), "fx replay: bad tape"));
}

test "a tape whose terminal no grid holds is refused in a plain sentence" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "size.fxtape");
    defer alloc.free(tape_path);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    const limits = "at most 262144 cells, rows times columns, and at most 65534 rows or columns";
    const resize_past = resizePayload(4, 65535);
    const Case = struct { cols: u16, rows: u16, frames: []const TestFrame, stderr: []const u8, code: []const u8 };
    const cases = [_]Case{
        .{ .cols = 4, .rows = 65535, .frames = &.{}, .stderr = "fx replay: bad tape: its terminal is 4 columns by 65535 rows, and fx replays " ++ limits ++ ".\n", .code = "TerminalTooLarge" },
        .{ .cols = 65535, .rows = 4, .frames = &.{}, .stderr = "fx replay: bad tape: its terminal is 65535 columns by 4 rows, and fx replays " ++ limits ++ ".\n", .code = "TerminalTooLarge" },
        .{ .cols = 52429, .rows = 5, .frames = &.{}, .stderr = "fx replay: bad tape: its terminal is 52429 columns by 5 rows, and fx replays " ++ limits ++ ".\n", .code = "TerminalTooLarge" },
        .{ .cols = 0, .rows = 5, .frames = &.{}, .stderr = "fx replay: bad tape: its terminal is 0 columns by 5 rows, and fx replays at least 1 row and 1 column.\n", .code = "InvalidGridSize" },
        .{
            .cols = 80,
            .rows = 24,
            .frames = &.{
                .{ .delta_ms = 0, .kind = .stdout, .payload = "hi" },
                .{ .delta_ms = 0, .kind = .resize, .payload = &resize_past },
            },
            .stderr = "fx replay: bad tape: frame 2 resizes its terminal to 4 columns by 65535 rows, and fx replays " ++ limits ++ ".\n",
            .code = "TerminalTooLarge",
        },
    };
    for (cases) |case| {
        const tape = try buildTape(alloc, case.cols, case.rows, "vtest", case.frames);
        defer alloc.free(tape);
        try writeTestFile(tape_path, tape);

        var text = CaptureOutput.init(alloc);
        defer text.deinit();
        try testing.expectEqual(@as(u8, 1), try runCaptured(alloc, &.{tape_arg}, &text));
        try testing.expectEqualStrings(case.stderr, text.stderr.written());
        try testing.expectEqualStrings("", text.stdout.written());

        var json = CaptureOutput.init(alloc);
        defer json.deinit();
        try testing.expectEqual(@as(u8, 1), try runCaptured(alloc, &.{ tape_arg, "--json" }, &json));
        try testing.expectEqualStrings("", json.stderr.written());
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, json.stdout.written(), " \t\r\n"), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(case.code, parsed.value.object.get("code").?.string);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, case.stderr, "\n"), parsed.value.object.get("error").?.string);
    }
}

test "a tape whose bytes the replay's grid does not read is refused in a plain sentence" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "refused.fxtape");
    defer alloc.free(tape_path);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);

    // The engine buffers at most 1 MiB of a synchronized update.
    const long_update = try alloc.alloc(u8, "\x1b[?2026h".len + 1024 * 1024 + 1);
    defer alloc.free(long_update);
    @memcpy(long_update[0.."\x1b[?2026h".len], "\x1b[?2026h");
    @memset(long_update["\x1b[?2026h".len..], 'x');

    const Case = struct { frames: []const TestFrame, stderr: []const u8, code: []const u8 };
    const cases = [_]Case{
        .{
            .frames = &.{
                .{ .delta_ms = 0, .kind = .stdout, .payload = "hi" },
                .{ .delta_ms = 0, .kind = .stdout, .payload = "\x1b[   " },
            },
            .stderr = "fx replay: bad tape: frame 2 writes a control sequence with more intermediate bytes than fx reads.\n",
            .code = "TooManyCsiIntermediates",
        },
        .{
            .frames = &.{.{ .delta_ms = 0, .kind = .stdout, .payload = "\x1b[;;;;;;;;;;;;;;;;m" }},
            .stderr = "fx replay: bad tape: frame 1 writes a control sequence with more parameters than fx reads.\n",
            .code = "TooManyCsiParameters",
        },
        .{
            .frames = &.{
                .{ .delta_ms = 0, .kind = .stdout, .payload = long_update[0..1024] },
                .{ .delta_ms = 0, .kind = .stdout, .payload = long_update[1024..] },
            },
            .stderr = "fx replay: bad tape: frame 2 writes a synchronized update longer than fx buffers.\n",
            .code = "SynchronizedUpdateTooLarge",
        },
    };
    for (cases) |case| {
        const tape = try buildTape(alloc, 80, 24, "vtest", case.frames);
        defer alloc.free(tape);
        try writeTestFile(tape_path, tape);

        var text = CaptureOutput.init(alloc);
        defer text.deinit();
        try testing.expectEqual(@as(u8, 1), try runCaptured(alloc, &.{tape_arg}, &text));
        try testing.expectEqualStrings(case.stderr, text.stderr.written());
        try testing.expectEqualStrings("", text.stdout.written());

        var json = CaptureOutput.init(alloc);
        defer json.deinit();
        try testing.expectEqual(@as(u8, 1), try runCaptured(alloc, &.{ tape_arg, "--json" }, &json));
        try testing.expectEqualStrings("", json.stderr.written());
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, json.stdout.written(), " \t\r\n"), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(case.code, parsed.value.object.get("code").?.string);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, case.stderr, "\n"), parsed.value.object.get("error").?.string);
    }
}

test "a tape at the widest size fx draws replays a wide character at its last column" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tape_path = try testPath(alloc, tmp.dir, "widest.fxtape");
    defer alloc.free(tape_path);
    const tape_arg = try alloc.dupeSentinel(u8, tape_path, 0);
    defer alloc.free(tape_arg);
    const tape = try buildTape(alloc, 65534, 4, "vtest", &.{
        .{ .delta_ms = 0, .kind = .stdout, .payload = "\x1b[1;65534H\u{754C}" },
    });
    defer alloc.free(tape);
    try writeTestFile(tape_path, tape);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try testing.expectEqual(@as(u8, 0), try runCaptured(alloc, &.{tape_arg}, &capture));
    try testing.expectEqualStrings("", capture.stderr.written());
    var rows = std.mem.splitScalar(u8, capture.stdout.written(), '\n');
    const first = rows.next().?;
    try testing.expectEqual(@as(usize, 65534 + 2), first.len);
    try testing.expect(std.mem.trim(u8, first, "| ").len == 0);
    try testing.expect(std.mem.startsWith(u8, rows.next().?, "|\u{754C}"));
}

test "argsContainJson uses cli_flags and skips --golden values and operands after --" {
    const alloc = testing.allocator;
    try testing.expect(!argsContainJson(&.{ "bad.fxtape", "--golden", "--json" }));
    try testing.expect(argsContainJson(&.{ "bad.fxtape", "--json" }));
    try testing.expect(!argsContainJson(&.{ "bad.fxtape", "--", "--json" }));

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const exit_code = try runCaptured(alloc, &.{ "--golden", "--json" }, &capture);
    try testing.expectEqual(@as(u8, output_contracts.usage_exit_code), exit_code);
    try testing.expectEqualStrings("", capture.stdout.written());
    try testing.expect(std.mem.startsWith(u8, capture.stderr.written(), "fx replay: missing tape path"));
}

test "ProcessOutput classifies BrokenPipe and closed-pty EIO while preserving real file errors" {
    const test_pty = @import("../shared/test_pty.zig");
    try testing.expectEqual(@as(anyerror, error.OutputReaderGone), ProcessOutput.classifyWriteError(-1, error.BrokenPipe));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(testing.io, "out.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try testing.expectEqual(@as(anyerror, error.InputOutput), ProcessOutput.classifyWriteError(file.handle, error.InputOutput));

    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |f| f.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;
    try testing.expectEqual(@as(anyerror, error.TerminalHungUp), ProcessOutput.classifyWriteError(slave.handle, error.InputOutput));
}

/// The most bytes of a tape that the replay fuzz target reads.
const replay_fuzz_buffer_bytes = 4096;

/// Whether a replay's grid takes a size: both sides above zero, and within
/// the grid limits (`terminal_contracts.gridSizeFits`).
fn replaySizeFits(cols: u16, rows: u16) bool {
    return cols > 0 and rows > 0 and terminal_contracts.gridSizeFits(cols, rows);
}

fn seedTapeHeader(comptime cols: u16, comptime rows: u16) []const u8 {
    return record_tape.magic ++
        std.mem.toBytes(std.mem.nativeToLittle(u16, cols)) ++
        std.mem.toBytes(std.mem.nativeToLittle(u16, rows)) ++
        std.mem.toBytes(std.mem.nativeToLittle(i64, 1_700_000_000_000)) ++
        "\x01v";
}

fn seedTapeFrame(comptime kind: u8, comptime payload: []const u8) []const u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(i32, 10)) ++
        [_]u8{kind} ++
        std.mem.toBytes(std.mem.nativeToLittle(u32, payload.len)) ++
        payload;
}

/// A tape is bytes from outside (RULES H8). What parses writes back the same.
/// A replay of it, on the grid and through the frame step `runWithOutput`
/// uses (`replayGrid`, `applyFrame`), takes exactly each size that fits,
/// stops at the first size or the first bytes that the grid does not take,
/// and ends on the screen of a grid that the target feeds each frame itself;
/// the round trip still reads every frame after a refusal.
fn fuzzReplayTape(_: void, smith: *testing.Smith) anyerror!void {
    const alloc = testing.allocator;
    var buffer: [replay_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var parser = record_tape.Parser.init(bytes) catch |err| switch (err) {
        error.TapeTooShort, error.BadTapeMagic, error.TruncatedVersion => return,
    };
    const header = parser.header;

    var again: std.Io.Writer.Allocating = .init(alloc);
    defer again.deinit();
    try again.writer.writeAll(record_tape.magic);
    try again.writer.writeInt(u16, header.cols, .little);
    try again.writer.writeInt(u16, header.rows, .little);
    try again.writer.writeInt(i64, header.epoch_ms, .little);
    try again.writer.writeByte(@intCast(header.version.len));
    try again.writer.writeAll(header.version);

    var grid: ?vt_emulator.Grid = replayGrid(alloc, header.cols, header.rows) catch |err| switch (err) {
        error.InvalidGridSize => null,
        else => return err,
    };
    defer if (grid) |*live| live.deinit();
    try testing.expectEqual(replaySizeFits(header.cols, header.rows), grid != null);
    if (grid) |*live| {
        try testing.expectEqual(header.cols, live.cols);
        try testing.expectEqual(header.rows, live.rows);
    }
    // A grid the target feeds itself, not through `applyFrame`, so a step
    // that reports a frame it never applied ends on another screen.
    var reference: ?vt_emulator.Grid = if (grid != null) try replayGrid(alloc, header.cols, header.rows) else null;
    defer if (reference) |*ref| ref.deinit();

    while (true) {
        const frame = (parser.next() catch |err| switch (err) {
            error.TruncatedFrameHeader, error.TruncatedFramePayload => break,
        }) orelse break;
        try again.writer.writeInt(i32, frame.delta_ms, .little);
        try again.writer.writeByte(@backingInt(frame.kind));
        try again.writer.writeInt(u32, @intCast(frame.payload.len), .little);
        try again.writer.writeAll(frame.payload);

        // What the target's own feed of this frame failed with, which the
        // step must report as the same refusal.
        var reference_refused: ?anyerror = null;
        if (reference) |*ref| switch (frame.kind) {
            .stdout => ref.feed(frame.payload) catch |err| {
                reference_refused = err;
            },
            .resize => if (frame.payload.len >= 4) {
                ref.resize(std.mem.readInt(u16, frame.payload[0..2], .little), std.mem.readInt(u16, frame.payload[2..4], .little)) catch |err| switch (err) {
                    error.InvalidGridSize => {
                        ref.deinit();
                        reference = null;
                    },
                    else => return err,
                };
            },
            else => {},
        };
        const live = if (grid) |*kept| kept else continue;
        // The size a resize frame asks for, read here rather than from the
        // step, so a step that skips or misreads it fails.
        const wanted: ?[2]u16 = if (frame.kind == .resize and frame.payload.len >= 4) .{
            std.mem.readInt(u16, frame.payload[0..2], .little),
            std.mem.readInt(u16, frame.payload[2..4], .little),
        } else null;
        switch (try applyFrame(live, frame)) {
            .stdout => {
                try testing.expect(frame.kind == .stdout);
                try testing.expectEqual(@as(?anyerror, null), reference_refused);
            },
            .resized => {
                const size = wanted orelse return error.TestUnexpectedResult;
                try testing.expect(replaySizeFits(size[0], size[1]));
                try testing.expectEqual(size[0], live.cols);
                try testing.expectEqual(size[1], live.rows);
            },
            .refused_size => |refused| {
                const size = wanted orelse return error.TestUnexpectedResult;
                try testing.expectEqual(size[0], refused.cols);
                try testing.expectEqual(size[1], refused.rows);
                try testing.expect(!replaySizeFits(refused.cols, refused.rows));
                live.deinit();
                grid = null;
                if (reference) |*ref| ref.deinit();
                reference = null;
            },
            .refused_bytes => |refused| {
                try testing.expect(frame.kind == .stdout);
                try testing.expectEqual(@as(?anyerror, refused), reference_refused);
                live.deinit();
                grid = null;
                if (reference) |*ref| ref.deinit();
                reference = null;
            },
            .none => {
                try testing.expect(frame.kind != .stdout);
                try testing.expect(wanted == null);
            },
        }
    }
    // The bytes up to a cut final frame are the header and the whole frames.
    try testing.expectEqualSlices(u8, bytes[0..parser.pos], again.written());
    try testing.expectEqual(grid != null, reference != null);
    if (grid) |*live| if (reference) |*ref| {
        var snapshot: std.ArrayList(u8) = .empty;
        defer snapshot.deinit(alloc);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(alloc);
        try live.snapshot(&snapshot);
        try ref.snapshot(&expected);
        try testing.expectEqualSlices(u8, expected.items, snapshot.items);
    };
}

test "a replayed tape parses or is refused on fuzzed bytes, what parses writes back the same, and its grid keeps each size that fits" {
    try testing.fuzz({}, fuzzReplayTape, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            seedTapeHeader(80, 24),
            seedTapeHeader(80, 24) ++ seedTapeFrame(1, "hi \x1b[31mred\x1b[0m\r\n"),
            seedTapeHeader(80, 24) ++ seedTapeFrame(3, "\x78\x00\x1e\x00") ++ seedTapeFrame(1, "wide \u{4f60}"),
            // A wide character in the last of the most columns, with and
            // without autowrap.
            seedTapeHeader(65534, 4) ++ seedTapeFrame(1, "\x1b[1;65534H\u{4f60}\x1b[?7l\x1b[3;65534H\u{4f60}"),
            seedTapeHeader(4, 65534) ++ seedTapeFrame(1, "\x1b[65534;1Hlast"),
            seedTapeHeader(80, 24) ++ seedTapeFrame(3, "\xff\xff\x04\x00") ++ seedTapeFrame(1, "after"),
            seedTapeHeader(65535, 4),
            seedTapeHeader(4, 65535),
            seedTapeHeader(0, 24),
            seedTapeHeader(80, 24) ++ seedTapeFrame(5, "marker") ++ seedTapeFrame(99, "unknown") ++ seedTapeFrame(4, "") ++ seedTapeFrame(2, "typed"),
            seedTapeHeader(80, 24) ++ seedTapeFrame(1, "cut")[0..7],
            // Bytes the grid does not read: a control sequence with three
            // intermediate bytes, and one with seventeen parameters.
            seedTapeHeader(80, 24) ++ seedTapeFrame(1, "\x1b[   ") ++ seedTapeFrame(1, "after"),
            seedTapeHeader(80, 24) ++ seedTapeFrame(1, "\x1b[;;;;;;;;;;;;;;;;m") ++ seedTapeFrame(1, "after"),
            "FXTP\x02" ++ seedTapeHeader(80, 24)[5..],
        }) ++ @import("fuzz_corpus").replay_tape.*),
    });
}

test "every saved input of the replay_tape fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").replay_tape, replay_fuzz_buffer_bytes);
}
