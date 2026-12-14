const std = @import("std");
const activity_overlay = @import("activity_overlay.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const frame_layout = @import("frame_layout.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");
const io_mod = @import("../../core/shared/io.zig");
const paint_plan = @import("paint_plan.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

/// How a frame shows the cells fx owns. Rule: fx ask under `NO_COLOR` or `TERM=dumb` shows them with no style at all.
/// `.styled` shows each cell's style; `.neutral` shows none of fx's color,
/// emphasis or hyperlinks.
pub const FramePresentation = enum {
    styled,
    neutral,
};

/// The style a frame of `presentation` shows a cell fx owns with: a neutral
/// frame shows none of fx's color, emphasis or hyperlinks. The frame and the
/// screen proof's expected rows both take a cell's style from here, so the
/// proof compares the shadow with what the frame writes.
pub fn presentedStyle(presentation: FramePresentation, style: vt_emulator.Style) vt_emulator.Style {
    return switch (presentation) {
        .styled => style,
        .neutral => .{},
    };
}

/// Writes raw transcript bytes, which reach the terminal without passing a
/// grid (a frame's document append or replay), as a frame of `presentation`
/// shows fx's cells: a neutral frame drops every SGR and OSC 8 sequence, so a
/// grid fed the output holds each cell with `presentedStyle(.neutral, ...)`;
/// a styled one drops only colors when `colors_enabled` is off. Returns how
/// many bytes it wrote for `bytes[0..mark]` (`vt_emulator.writeRawStyles`).
pub fn writePresented(out: *std.Io.Writer, presentation: FramePresentation, bytes: []const u8, mark: usize) !usize {
    const styles: vt_emulator.RawStyles = switch (presentation) {
        .neutral => .none,
        .styled => if (vt_emulator.colors_enabled) .all else .no_colors,
    };
    return vt_emulator.writeRawStyles(out, styles, bytes, mark);
}

const Allocator = std.mem.Allocator;

pub const FrameCell = struct {
    codepoint: u21,
    width: u8,
    /// If non-zero, the id is owned by this FrameSurface's combining
    /// suffix pool, not by a temporary source grid.
    combining_suffix_id: u32 = 0,
    /// If `style.hyperlink_id != 0`, the id is owned by this
    /// FrameSurface's hyperlink pool, not by a temporary source grid.
    style: vt_emulator.Style,
    owner: paint_plan.CellOwner,
};

pub const OwnerWritePolicy = enum {
    same_owner,
    activity_over_transcript,
    diagnostic_overwrite,
};

pub const FrameSurfaceError = error{
    OutOfMemory,
    InvalidGridSize,
    AnsiBandOverflow,
    /// A band's bytes failed the terminal engine for a reason other than
    /// memory; the trace names it.
    AnsiBandUnreadable,
    OutOfBounds,
    OwnerConflict,
    PreservedShellMutation,
    WriteOutsideBand,
    UnownedFxCell,
    CursorOutOfBounds,
    WideCellInvariantViolation,
    MissingHyperlinkResource,
    MissingCombiningSuffixResource,
};

pub const AnsiBandWriteResult = struct {
    rows_touched: u16,
    first_row: u16,
    last_row: u16,
};

const AnsiBandWritePlan = struct {
    start_row: u16,
    max_rows: u16,
    owner: paint_plan.CellOwner,
    policy: OwnerWritePolicy,
    autowrap: bool,

    fn resolve(
        surface: FrameSurface,
        start_row: u16,
        max_rows: u16,
        owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
        autowrap: bool,
    ) FrameSurfaceError!AnsiBandWritePlan {
        if (start_row == 0 or max_rows == 0) return error.WriteOutsideBand;
        const end_row = start_row +| max_rows -| 1;
        if (end_row > surface.rows) return error.WriteOutsideBand;

        var dest_row = start_row;
        while (dest_row <= end_row) : (dest_row += 1) {
            if (!surface.ownerPlannedForRow(dest_row, owner, policy)) return error.WriteOutsideBand;
        }

        return .{
            .start_row = start_row,
            .max_rows = max_rows,
            .owner = owner,
            .policy = policy,
            .autowrap = autowrap,
        };
    }

    fn destRow(self: AnsiBandWritePlan, source_row: u16) u16 {
        return self.start_row + source_row - 1;
    }

    fn overflowed(self: AnsiBandWritePlan, grid: vt_emulator.Grid, stats: vt_emulator.FeedStats) bool {
        return stats.scrolled or stats.max_row_touched > self.max_rows or grid.cursor_row > self.max_rows;
    }

    fn result(self: AnsiBandWritePlan, stats: vt_emulator.FeedStats) AnsiBandWriteResult {
        if (stats.max_row_touched == 0) {
            return .{ .rows_touched = 0, .first_row = 0, .last_row = 0 };
        }
        return .{
            .rows_touched = stats.max_row_touched,
            .first_row = self.start_row,
            .last_row = self.start_row + stats.max_row_touched - 1,
        };
    }
};

const AnsiBandFeed = struct {
    grid: vt_emulator.Grid,
    stats: vt_emulator.FeedStats,
};

pub const FrameSurface = struct {
    alloc: Allocator,
    rows: u16,
    cols: u16,
    cells: []FrameCell,
    hyperlinks: std.ArrayList(vt_emulator.HyperlinkResource) = .empty,
    combining_suffixes: std.ArrayList([]u8) = .empty,
    plan: paint_plan.PaintPlan,
    cursor_target: ?paint_plan.FrameCursorTarget,
    /// The escape map from the theme in use to the theme the screen shows,
    /// as a theme switch's retint takes it (`theme_retint.tokens`), so every
    /// band painted this frame shows in that theme. Rows kept from the
    /// shadow are not painted, so they keep the colors the terminal shows.
    /// Empty while the screen shows the theme in use.
    shown_theme: []const theme_retint.Token = &.{},

    pub fn initFromShadow(alloc: Allocator, plan: paint_plan.PaintPlan, previous: vt_emulator.Grid) FrameSurfaceError!FrameSurface {
        if (plan.layout.rows == 0 or plan.layout.cols == 0) return error.InvalidGridSize;
        if (previous.rows != plan.layout.rows or previous.cols != plan.layout.cols) return error.InvalidGridSize;

        const cell_count = @as(usize, plan.layout.rows) * @as(usize, plan.layout.cols);
        const cells = try alloc.alloc(FrameCell, cell_count);

        var surface = FrameSurface{
            .alloc = alloc,
            .rows = plan.layout.rows,
            .cols = plan.layout.cols,
            .cells = cells,
            .plan = plan,
            .cursor_target = plan.cursor_target,
        };
        errdefer surface.deinit();
        try surface.importHyperlinkPool(previous);
        try surface.importCombiningSuffixPool(previous);

        var row: u16 = 1;
        while (row <= surface.rows) : (row += 1) {
            const owner = surface.initialOwnerForRow(row);
            var col: u16 = 1;
            while (col <= surface.cols) : (col += 1) {
                const idx = surface.index(row, col) orelse return error.OutOfBounds;
                if (owner == .preserved_shell) {
                    const source_cell = previous.cellAt(row, col) orelse return error.InvalidGridSize;
                    surface.cells[idx] = try surface.frameCellFromAuthoritativeGrid(previous, source_cell, owner);
                } else {
                    surface.cells[idx] = blankCell(owner);
                }
            }
        }

        return surface;
    }

    pub fn retainTranscriptBandFromGrid(
        self: *FrameSurface,
        source: vt_emulator.Grid,
        source_area: frame_layout.FrameRect,
    ) FrameSurfaceError!void {
        if (source.rows != self.rows or source.cols != self.cols) return error.InvalidGridSize;
        if (source_area.isEmpty()) return;
        if (!self.plan.transcript_band.containsRow(source_area.top) or
            !self.plan.transcript_band.containsRow(source_area.bottom))
        {
            return error.WriteOutsideBand;
        }

        var row = source_area.top;
        while (row <= source_area.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= self.cols) : (col += 1) {
                const idx = self.index(row, col) orelse return error.OutOfBounds;
                const source_cell = source.cellAt(row, col) orelse return error.InvalidGridSize;
                self.cells[idx] = try self.frameCellFromAuthoritativeGrid(
                    source,
                    source_cell,
                    .transcript,
                );
            }
        }
    }

    pub fn deinit(self: *FrameSurface) void {
        self.alloc.free(self.cells);
        for (self.hyperlinks.items) |*link| link.deinit(self.alloc);
        self.hyperlinks.deinit(self.alloc);
        for (self.combining_suffixes.items) |suffix| self.alloc.free(suffix);
        self.combining_suffixes.deinit(self.alloc);
    }

    pub fn cellAt(self: FrameSurface, row: u16, col: u16) ?FrameCell {
        const idx = self.index(row, col) orelse return null;
        return self.cells[idx];
    }

    pub fn hyperlinkUrl(self: FrameSurface, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.hyperlinks.items.len) return null;
        return self.hyperlinks.items[id - 1].uri;
    }

    pub fn hyperlinkParams(self: FrameSurface, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.hyperlinks.items.len) return null;
        return self.hyperlinks.items[id - 1].params;
    }

    pub fn combiningSuffix(self: FrameSurface, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.combining_suffixes.items.len) return null;
        return self.combining_suffixes.items[id - 1];
    }

    fn internHyperlink(self: *FrameSurface, uri: []const u8, params: []const u8) FrameSurfaceError!u32 {
        for (self.hyperlinks.items, 0..) |link, idx| {
            if (link.eql(uri, params)) return @intCast(idx + 1);
        }
        const link = try vt_emulator.HyperlinkResource.init(self.alloc, uri, params);
        errdefer link.deinit(self.alloc);
        try self.hyperlinks.append(self.alloc, link);
        return @intCast(self.hyperlinks.items.len);
    }

    fn internCombiningSuffix(self: *FrameSurface, bytes: []const u8) FrameSurfaceError!u32 {
        for (self.combining_suffixes.items, 0..) |suffix, idx| {
            if (std.mem.eql(u8, suffix, bytes)) return @intCast(idx + 1);
        }
        const dup = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(dup);
        try self.combining_suffixes.append(self.alloc, dup);
        return @intCast(self.combining_suffixes.items.len);
    }

    pub fn writeCell(self: *FrameSurface, row: u16, col: u16, cell: FrameCell, policy: OwnerWritePolicy) FrameSurfaceError!void {
        const idx = self.index(row, col) orelse return error.OutOfBounds;
        if (cell.width > 2) return error.WideCellInvariantViolation;
        if (cell.width == 2 and col == self.cols) return error.WideCellInvariantViolation;
        if (cell.width == 0 and cell.combining_suffix_id != 0) return error.WideCellInvariantViolation;
        try self.validateWrite(row, col, self.cells[idx].owner, cell.owner, policy);
        self.cells[idx] = cell;
    }

    /// Feeds ANSI bytes through a temporary VT grid, checks for overflow
    /// before copying cells, then remaps grid-local hyperlink IDs into
    /// this surface's hyperlink pool.
    pub fn writeAnsiBand(
        self: *FrameSurface,
        start_row: u16,
        max_rows: u16,
        bytes: []const u8,
        owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
    ) FrameSurfaceError!AnsiBandWriteResult {
        return self.writeAnsiBandWithAutowrap(start_row, max_rows, bytes, owner, policy, true);
    }

    /// Feed ANSI bytes with DECAWM disabled. Footer rows are painted as
    /// terminal lines, and fx keeps autowrap disabled session-wide.
    pub fn writeAnsiBandNoWrap(
        self: *FrameSurface,
        start_row: u16,
        max_rows: u16,
        bytes: []const u8,
        owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
    ) FrameSurfaceError!AnsiBandWriteResult {
        return self.writeAnsiBandWithAutowrap(start_row, max_rows, bytes, owner, policy, false);
    }

    fn writeAnsiBandWithAutowrap(
        self: *FrameSurface,
        start_row: u16,
        max_rows: u16,
        bytes: []const u8,
        owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
        autowrap: bool,
    ) FrameSurfaceError!AnsiBandWriteResult {
        const plan = try AnsiBandWritePlan.resolve(self.*, start_row, max_rows, owner, policy, autowrap);
        var feed = try self.feedAnsiBand(plan, bytes);
        defer feed.grid.deinit();

        try self.copyAnsiBandCells(plan, feed.grid);
        return plan.result(feed.stats);
    }

    fn feedAnsiBand(self: *FrameSurface, plan: AnsiBandWritePlan, bytes: []const u8) FrameSurfaceError!AnsiBandFeed {
        var temp = vt_emulator.Grid.init(self.alloc, self.cols, plan.max_rows +| 1) catch |err| switch (err) {
            error.InvalidGridSize => return error.InvalidGridSize,
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer temp.deinit();
        temp.autowrap = plan.autowrap;
        // A band holds outside text, such as a server's sign-in address or a
        // link in a model's question, so a link or marks past the engine's
        // limits draw unlinked or without the extra marks instead of failing
        // the frame, which would end fx.
        temp.over_limit = .drop;

        const retinted = try theme_retint.rewrite(self.alloc, bytes, self.shown_theme);
        defer if (retinted) |text| self.alloc.free(text);
        const shown = retinted orelse bytes;

        var stats: vt_emulator.FeedStats = .{};
        temp.feedWithStats(shown, &stats) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // Under `.drop` only bytes fx should never write are left, such
            // as a CSI with more parameters than the engine reads. They end
            // the frame under their own name, never as a failed allocation.
            debug_trace.logf("frame_surface", "band feed failed err={s} bytes={d}", .{ @errorName(err), shown.len });
            return error.AnsiBandUnreadable;
        };
        if (plan.overflowed(temp, stats)) return error.AnsiBandOverflow;

        return .{ .grid = temp, .stats = stats };
    }

    fn copyAnsiBandCells(self: *FrameSurface, plan: AnsiBandWritePlan, source: vt_emulator.Grid) FrameSurfaceError!void {
        var source_row: u16 = 1;
        while (source_row <= plan.max_rows) : (source_row += 1) {
            const dest_row = plan.destRow(source_row);
            var col: u16 = 1;
            while (col <= self.cols) : (col += 1) {
                const source_cell = source.cellAt(source_row, col) orelse return error.InvalidGridSize;
                const frame_cell = try self.frameCellFromGrid(source, source_cell, plan.owner);
                try self.writeCell(dest_row, col, frame_cell, plan.policy);
            }
        }
    }

    pub fn copyToTargetGrid(self: FrameSurface, alloc: Allocator) !vt_emulator.Grid {
        var target = try vt_emulator.Grid.init(alloc, self.cols, self.rows);
        errdefer target.deinit();

        try target.hyperlink_pool.ensureTotalCapacity(alloc, self.hyperlinks.items.len);
        for (self.hyperlinks.items) |link| {
            const dup = try link.clone(alloc);
            target.hyperlink_pool.appendAssumeCapacity(dup);
            target.hyperlink_pool_bytes += dup.uri.len + dup.params.len;
        }

        try target.combining_suffix_pool.ensureTotalCapacity(alloc, self.combining_suffixes.items.len);
        for (self.combining_suffixes.items) |suffix| {
            const dup = try alloc.dupe(u8, suffix);
            target.combining_suffix_pool.appendAssumeCapacity(dup);
        }

        for (self.cells, 0..) |cell, idx| {
            target.cells[idx] = .{
                .codepoint = cell.codepoint,
                .width = cell.width,
                .combining_suffix_id = cell.combining_suffix_id,
                .style = cell.style,
            };
        }
        if (self.cursor_target) |cursor| {
            target.cursor_row = cursor.row;
            target.cursor_col = cursor.col;
            target.cursor_visible = cursor.visible;
        }
        return target;
    }

    /// Removes fx-owned color, emphasis, and hyperlink presentation while
    /// preserving glyphs, geometry, ownership, and shell-owned cells.
    pub fn neutralizeFxOwnedPresentation(self: *FrameSurface) void {
        for (self.cells) |*cell| {
            if (cell.owner == .preserved_shell) continue;
            cell.style = presentedStyle(.neutral, cell.style);
        }
    }

    pub fn validate(self: FrameSurface) FrameSurfaceError!void {
        if (self.cells.len != @as(usize, self.rows) * @as(usize, self.cols)) return error.InvalidGridSize;
        if (self.cursor_target) |cursor| {
            if (cursor.row == 0 or cursor.row > self.rows or cursor.col == 0 or cursor.col > self.cols) {
                return error.CursorOutOfBounds;
            }
        }

        var row: u16 = 1;
        while (row <= self.rows) : (row += 1) {
            var col: u16 = 1;
            while (col <= self.cols) : (col += 1) {
                const cell = self.cellAt(row, col).?;
                if (!self.ownerLegalAt(row, cell.owner)) return error.UnownedFxCell;
                try self.validateWideCell(row, col, cell);
            }
        }
    }

    fn initialOwnerForRow(self: FrameSurface, row: u16) paint_plan.CellOwner {
        if (self.plan.preserved_band.containsRow(row)) return .preserved_shell;
        if (self.plan.blank_band.containsRow(row)) return .gap;
        if (self.plan.activity_band.containsRow(row)) return .activity;
        if (self.plan.footer_gap_band.containsRow(row)) return .gap;
        if (self.plan.footer_band.containsRow(row)) return .footer;
        if (self.plan.transcript_band.containsRow(row)) return .transcript;
        if (self.invalidationContains(row)) return .diagnostic_clear;
        return .preserved_shell;
    }

    fn frameCellFromGrid(self: *FrameSurface, grid: vt_emulator.Grid, cell: vt_emulator.Cell, owner: paint_plan.CellOwner) FrameSurfaceError!FrameCell {
        return .{
            .codepoint = cell.codepoint,
            .width = cell.width,
            .combining_suffix_id = try self.remapCombiningSuffixFromGrid(grid, cell.combining_suffix_id),
            .style = try self.remapStyleFromGrid(grid, cell.style),
            .owner = owner,
        };
    }

    fn importHyperlinkPool(self: *FrameSurface, grid: vt_emulator.Grid) FrameSurfaceError!void {
        std.debug.assert(self.hyperlinks.items.len == 0);
        try self.hyperlinks.ensureTotalCapacity(self.alloc, grid.hyperlink_pool.items.len);
        for (grid.hyperlink_pool.items) |link| {
            const dup = try link.clone(self.alloc);
            self.hyperlinks.appendAssumeCapacity(dup);
        }
    }

    fn importCombiningSuffixPool(self: *FrameSurface, grid: vt_emulator.Grid) FrameSurfaceError!void {
        std.debug.assert(self.combining_suffixes.items.len == 0);
        try self.combining_suffixes.ensureTotalCapacity(self.alloc, grid.combining_suffix_pool.items.len);
        for (grid.combining_suffix_pool.items) |bytes| {
            const dup = try self.alloc.dupe(u8, bytes);
            self.combining_suffixes.appendAssumeCapacity(dup);
        }
    }

    fn frameCellFromAuthoritativeGrid(
        self: *FrameSurface,
        grid: vt_emulator.Grid,
        cell: vt_emulator.Cell,
        owner: paint_plan.CellOwner,
    ) FrameSurfaceError!FrameCell {
        if (cell.style.hyperlink_id != 0) {
            const source_uri = grid.hyperlinkUrl(cell.style.hyperlink_id) orelse
                return error.MissingHyperlinkResource;
            const imported_uri = self.hyperlinkUrl(cell.style.hyperlink_id) orelse
                return error.MissingHyperlinkResource;
            const source_params = grid.hyperlinkParams(cell.style.hyperlink_id) orelse
                return error.MissingHyperlinkResource;
            const imported_params = self.hyperlinkParams(cell.style.hyperlink_id) orelse
                return error.MissingHyperlinkResource;
            if (!std.mem.eql(u8, source_uri, imported_uri) or
                !std.mem.eql(u8, source_params, imported_params))
            {
                return error.MissingHyperlinkResource;
            }
        }
        if (cell.combining_suffix_id != 0) {
            const source_suffix = grid.combiningSuffix(cell.combining_suffix_id) orelse
                return error.MissingCombiningSuffixResource;
            const imported_suffix = self.combiningSuffix(cell.combining_suffix_id) orelse
                return error.MissingCombiningSuffixResource;
            if (!std.mem.eql(u8, source_suffix, imported_suffix)) {
                return error.MissingCombiningSuffixResource;
            }
        }
        return .{
            .codepoint = cell.codepoint,
            .width = cell.width,
            .combining_suffix_id = cell.combining_suffix_id,
            .style = cell.style,
            .owner = owner,
        };
    }

    fn remapCombiningSuffixFromGrid(self: *FrameSurface, grid: vt_emulator.Grid, id: u32) FrameSurfaceError!u32 {
        if (id == 0) return 0;
        const suffix = grid.combiningSuffix(id) orelse return error.MissingCombiningSuffixResource;
        return self.internCombiningSuffix(suffix);
    }

    fn remapStyleFromGrid(self: *FrameSurface, grid: vt_emulator.Grid, style: vt_emulator.Style) FrameSurfaceError!vt_emulator.Style {
        if (style.hyperlink_id == 0) return style;
        const uri = grid.hyperlinkUrl(style.hyperlink_id) orelse return error.MissingHyperlinkResource;
        const params = grid.hyperlinkParams(style.hyperlink_id) orelse return error.MissingHyperlinkResource;
        var remapped = style;
        remapped.hyperlink_id = try self.internHyperlink(uri, params);
        return remapped;
    }

    fn validateWrite(
        self: FrameSurface,
        row: u16,
        col: u16,
        current_owner: paint_plan.CellOwner,
        next_owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
    ) FrameSurfaceError!void {
        if (current_owner == .preserved_shell) {
            self.traceOwnerViolation(row, col, current_owner, next_owner, policy, "preserved_shell_mutation");
            return error.PreservedShellMutation;
        }
        if (!self.ownerPlannedForRow(row, next_owner, policy)) {
            self.traceOwnerViolation(row, col, current_owner, next_owner, policy, "write_outside_band");
            return error.WriteOutsideBand;
        }
        if (current_owner == next_owner) return;
        if (policy == .activity_over_transcript and
            next_owner == .activity and
            current_owner == .transcript and
            self.activityOverlayRow() == row)
        {
            return;
        }
        if (policy == .diagnostic_overwrite and next_owner == .diagnostic_clear) return;
        self.traceOwnerViolation(row, col, current_owner, next_owner, policy, "owner_conflict");
        return error.OwnerConflict;
    }

    fn traceOwnerViolation(
        self: FrameSurface,
        row: u16,
        col: u16,
        current_owner: paint_plan.CellOwner,
        next_owner: paint_plan.CellOwner,
        policy: OwnerWritePolicy,
        reason: []const u8,
    ) void {
        debug_trace.logf(
            "frame_owner_violation",
            "row={d} col={d} previous_owner={s} next_owner={s} policy={s} reason={s} invalidation={s}",
            .{
                row,
                col,
                @tagName(current_owner),
                @tagName(next_owner),
                @tagName(policy),
                reason,
                firstInvalidationName(self.plan.invalidation),
            },
        );
    }

    fn ownerPlannedForRow(self: FrameSurface, row: u16, owner: paint_plan.CellOwner, policy: OwnerWritePolicy) bool {
        return switch (owner) {
            .preserved_shell => self.plan.preserved_band.containsRow(row),
            .transcript => self.plan.transcript_band.containsRow(row),
            .gap => self.plan.blank_band.containsRow(row) or self.plan.footer_gap_band.containsRow(row),
            .activity => self.plan.activity_band.containsRow(row) or
                (policy == .activity_over_transcript and self.activityOverlayRow() == row),
            .footer => self.plan.footer_band.containsRow(row),
            .diagnostic_clear => self.invalidationContains(row) or policy == .diagnostic_overwrite,
        };
    }

    fn ownerLegalAt(self: FrameSurface, row: u16, owner: paint_plan.CellOwner) bool {
        return switch (owner) {
            .preserved_shell => self.plan.preserved_band.containsRow(row) or !self.anyOwnedBandContains(row),
            .transcript => self.plan.transcript_band.containsRow(row),
            .gap => self.plan.blank_band.containsRow(row) or self.plan.footer_gap_band.containsRow(row),
            .activity => self.plan.activity_band.containsRow(row) or self.activityOverlayRow() == row,
            .footer => self.plan.footer_band.containsRow(row),
            .diagnostic_clear => self.invalidationContains(row),
        };
    }

    fn anyOwnedBandContains(self: FrameSurface, row: u16) bool {
        return self.plan.transcript_band.containsRow(row) or
            self.plan.blank_band.containsRow(row) or
            self.plan.activity_band.containsRow(row) or
            self.plan.footer_gap_band.containsRow(row) or
            self.plan.footer_band.containsRow(row) or
            self.invalidationContains(row);
    }

    fn activityOverlayRow(self: FrameSurface) u16 {
        return switch (self.plan.activity) {
            .overlay_entry => |row| row,
            .none, .transient_row => 0,
        };
    }

    fn invalidationContains(self: FrameSurface, row: u16) bool {
        for (self.plan.invalidation.ranges()) |range| {
            if (row >= range.top and row <= range.bottom) return true;
        }
        return false;
    }

    fn validateWideCell(self: FrameSurface, row: u16, col: u16, cell: FrameCell) FrameSurfaceError!void {
        switch (cell.width) {
            0 => {
                if (col == 1) return error.WideCellInvariantViolation;
                const prev = self.cellAt(row, col - 1).?;
                if (prev.width != 2 or
                    cell.codepoint != 0 or
                    cell.combining_suffix_id != 0 or
                    !cell.style.eql(prev.style))
                {
                    return error.WideCellInvariantViolation;
                }
            },
            1 => {},
            2 => {
                if (col == self.cols) return error.WideCellInvariantViolation;
                const next = self.cellAt(row, col + 1).?;
                if (next.width != 0 or
                    next.codepoint != 0 or
                    next.combining_suffix_id != 0 or
                    !next.style.eql(cell.style))
                {
                    return error.WideCellInvariantViolation;
                }
            },
            else => return error.WideCellInvariantViolation,
        }
    }

    fn index(self: FrameSurface, row: u16, col: u16) ?usize {
        if (row == 0 or row > self.rows) return null;
        if (col == 0 or col > self.cols) return null;
        return (@as(usize, row) - 1) * @as(usize, self.cols) + (@as(usize, col) - 1);
    }
};

fn blankCell(owner: paint_plan.CellOwner) FrameCell {
    return .{
        .codepoint = ' ',
        .width = 1,
        .style = .{},
        .owner = owner,
    };
}

fn firstInvalidationName(set: paint_plan.FrameInvalidationSet) []const u8 {
    if (set.len == 0) return "none";
    return @tagName(set.ranges()[0].reason);
}

fn testPlan(activity: paint_plan.CellOwner) paint_plan.PaintPlan {
    const activity_placement: activity_overlay.ActivityPlacement = if (activity == .activity)
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } }
    else
        .none;
    const activity_band = if (activity == .activity)
        paint_plan.FrameBand{ .top = 4, .bottom = 4, .owner = .activity }
    else
        paint_plan.FrameBand.empty(.activity);

    return .{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 5,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = 4,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 2,
        },
        .footer = .{
            .top = 5,
            .top_divider = 5,
            .banner = 5,
            .banner_active = false,
            .input_base = 5,
            .picker_divider = 5,
            .picker_start = 6,
            .bottom_divider = 5,
            .hint = 6,
            .total_rows = 2,
        },
        .activity = activity_placement,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 4, .owner = .transcript },
        .activity_band = activity_band,
        .footer_band = .{ .top = 5, .bottom = 6, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 5, .col = 1, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
}

fn overlayPlan() paint_plan.PaintPlan {
    var plan = testPlan(.transcript);
    plan.activity = .{ .overlay_entry = 3 };
    plan.activity_band = paint_plan.FrameBand.empty(.activity);
    return plan;
}

fn shadowGrid(alloc: Allocator, cols: u16, rows: u16) !vt_emulator.Grid {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    errdefer grid.deinit();
    try grid.feed("\x1b[1;1Hshell");
    return grid;
}

test "frame surface preserves shell rows from shadow" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    try std.testing.expectEqual(@as(u21, 's'), surface.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.preserved_shell, surface.cellAt(1, 1).?.owner);
}

test "frame surface presentation neutralization preserves shell cells and fx geometry" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    try shadow.feed("\x1b[1;1H\x1b[31mS\x1b]8;;https://shell.example\x1b\\H\x1b]8;;\x1b\\\x1b[0m");
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    _ = try surface.writeAnsiBand(
        2,
        1,
        "\x1b[1;32mF\x1b]8;;https://fx.example\x1b\\X\x1b]8;;\x1b\\\x1b[0m",
        .transcript,
        .same_owner,
    );
    const preserved_before = surface.cellAt(1, 1).?;
    const fx_before = surface.cellAt(2, 1).?;
    try std.testing.expect(!fx_before.style.eql(.{}));

    surface.neutralizeFxOwnedPresentation();

    const preserved_after = surface.cellAt(1, 1).?;
    const fx_after = surface.cellAt(2, 1).?;
    try std.testing.expect(std.meta.eql(preserved_before, preserved_after));
    try std.testing.expectEqual(fx_before.codepoint, fx_after.codepoint);
    try std.testing.expectEqual(fx_before.width, fx_after.width);
    try std.testing.expectEqual(fx_before.combining_suffix_id, fx_after.combining_suffix_id);
    try std.testing.expectEqual(fx_before.owner, fx_after.owner);
    try std.testing.expect(fx_after.style.eql(.{}));
}

test "a band painted while the screen shows another theme takes that theme's color for each slot" {
    const alloc = std.testing.allocator;
    var shadow = try shadowGrid(alloc, 8, 6);
    defer shadow.deinit();
    try shadow.feed("\x1b[1;1H\x1b[31mS\x1b[0m");
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const dotmatrix = try shared_theme.parse(scratch.allocator(), shared_theme.namedTheme("dotmatrix").?.bytes(false), .{});
    var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    var surface = try FrameSurface.initFromShadow(alloc, testPlan(.transcript), shadow);
    defer surface.deinit();
    surface.shown_theme = theme_retint.tokens(shared_theme.fx_dark, dotmatrix, &buf);

    // fx's status line and dim text share one color but not one escape, so
    // each shows in its own dotmatrix color, as a theme switch shows them.
    const text = try std.mem.concat(alloc, u8, &.{ shared_theme.fx_dark.statusline_style, "S", shared_theme.fx_dark.dim_style, "D\x1b[0m" });
    defer alloc.free(text);
    _ = try surface.writeAnsiBand(2, 1, text, .transcript, .same_owner);
    var reader = try vt_emulator.Grid.init(alloc, 1, 1);
    defer reader.deinit();
    try reader.feed(dotmatrix.statusline_style);
    try std.testing.expect(surface.cellAt(2, 1).?.style.fg.eql(reader.current_style.fg));
    try reader.feed(dotmatrix.dim_style);
    try std.testing.expect(surface.cellAt(2, 2).?.style.fg.eql(reader.current_style.fg));
    try std.testing.expect(!surface.cellAt(2, 1).?.style.fg.eql(surface.cellAt(2, 2).?.style.fg));
    // Shell rows are copied, not painted, so they keep their own colors.
    try std.testing.expectEqual(paint_plan.CellOwner.preserved_shell, surface.cellAt(1, 1).?.owner);
    try std.testing.expect(surface.cellAt(1, 1).?.style.fg.eql(.{ .indexed = 1 }));
}

test "frame surface initializes transcript footer and activity owners" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.activity), shadow);
    defer surface.deinit();

    try std.testing.expectEqual(paint_plan.CellOwner.transcript, surface.cellAt(2, 1).?.owner);
    try std.testing.expectEqual(paint_plan.CellOwner.activity, surface.cellAt(4, 1).?.owner);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, surface.cellAt(5, 1).?.owner);
}

test "frame surface initializes owned gap rows as blank target cells" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    try shadow.feed("\x1b[3;1Hstale");

    var plan = testPlan(.activity);
    plan.transcript_band.bottom = 2;
    plan.blank_band = .{ .top = 3, .bottom = 3, .owner = .gap };
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    try std.testing.expectEqual(paint_plan.CellOwner.gap, surface.cellAt(3, 1).?.owner);
    try std.testing.expectEqual(@as(u21, ' '), surface.cellAt(3, 1).?.codepoint);
}

test "frame surface rejects preserved shell mutation" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    try std.testing.expectError(error.PreservedShellMutation, surface.writeCell(1, 1, blankCell(.preserved_shell), .same_owner));
}

test "full-terminal scroll invalidation does not allow painting preserved shell rows" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = 6 });
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    try std.testing.expectError(error.WriteOutsideBand, surface.writeAnsiBand(1, 1, "fx", .transcript, .same_owner));
    try std.testing.expectEqual(paint_plan.CellOwner.preserved_shell, surface.cellAt(1, 1).?.owner);
}

test "frame surface permits activity over transcript only for overlay policy" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, overlayPlan(), shadow);
    defer surface.deinit();

    const activity_cell = FrameCell{ .codepoint = '*', .width = 1, .style = .{}, .owner = .activity };
    try std.testing.expectError(error.WriteOutsideBand, surface.writeCell(3, 1, activity_cell, .same_owner));
    try surface.writeCell(3, 1, activity_cell, .activity_over_transcript);
    try std.testing.expectEqual(paint_plan.CellOwner.activity, surface.cellAt(3, 1).?.owner);
}

test "frame surface traces owner violations without cell payloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "frame_owner_violation");

    var shadow = try shadowGrid(alloc, 8, 6);
    defer shadow.deinit();
    var plan = overlayPlan();
    try plan.invalidation.append(.{ .reason = .resize, .top = 2, .bottom = 4 });
    var surface = try FrameSurface.initFromShadow(alloc, plan, shadow);
    defer surface.deinit();

    const activity_cell = FrameCell{ .codepoint = '*', .width = 1, .style = .{}, .owner = .activity };
    try surface.writeCell(3, 1, activity_cell, .activity_over_transcript);
    const transcript_cell = FrameCell{ .codepoint = 's', .width = 1, .style = .{}, .owner = .transcript };
    try std.testing.expectError(error.OwnerConflict, surface.writeCell(3, 1, transcript_cell, .same_owner));

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "[frame_owner_violation]") != null);
    try std.testing.expect(std.mem.find(u8, trace, "row=3 col=1") != null);
    try std.testing.expect(std.mem.find(u8, trace, "previous_owner=activity next_owner=transcript") != null);
    try std.testing.expect(std.mem.find(u8, trace, "invalidation=resize") != null);
    try std.testing.expect(std.mem.find(u8, trace, "secret") == null);
    try std.testing.expect(std.mem.find(u8, trace, "transcript text") == null);
}

test "frame surface rejects footer over activity" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.activity), shadow);
    defer surface.deinit();

    try std.testing.expectError(error.WriteOutsideBand, surface.writeCell(4, 1, blankCell(.footer), .same_owner));
}

test "frame surface validates band ownership before parsing ansi bytes" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    try std.testing.expectError(
        error.WriteOutsideBand,
        surface.writeAnsiBand(4, 1, "a\nb\nc", .footer, .same_owner),
    );
    try std.testing.expectEqual(paint_plan.CellOwner.transcript, surface.cellAt(4, 1).?.owner);
    try std.testing.expectEqual(@as(u21, ' '), surface.cellAt(4, 1).?.codepoint);
}

test "frame surface writeAnsiBand copies soft-wrapped continuation rows" {
    var shadow = try shadowGrid(std.testing.allocator, 4, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 4;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    const result = try surface.writeAnsiBand(2, 2, "abcdef", .transcript, .same_owner);
    try std.testing.expectEqual(@as(u16, 2), result.rows_touched);
    try std.testing.expectEqual(@as(u21, 'a'), surface.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'e'), surface.cellAt(3, 1).?.codepoint);
}

test "frame surface writeAnsiBand fits decomposed text in its display width" {
    var shadow = try shadowGrid(std.testing.allocator, 4, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 4;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    const result = try surface.writeAnsiBand(
        2,
        1,
        "e\u{0301}e\u{0301}e\u{0301}e\u{0301}",
        .transcript,
        .same_owner,
    );
    try std.testing.expectEqual(@as(u16, 1), result.rows_touched);

    var target = try surface.copyToTargetGrid(std.testing.allocator);
    defer target.deinit();
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(std.testing.allocator);
    try target.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings(
        "e\u{0301}e\u{0301}e\u{0301}e\u{0301}",
        row_text.items,
    );
}

test "frame surface preserves Unicode display-unit suffix bytes" {
    var shadow = try shadowGrid(std.testing.allocator, 10, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 10;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    const text = "\u{2600}\u{FE0E}\u{1F44D}\u{1F3FD}\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}\u{1F469}\u{200D}\u{1F4BB}";
    const result = try surface.writeAnsiBand(2, 1, text, .transcript, .same_owner);
    try std.testing.expectEqual(@as(u16, 1), result.rows_touched);

    var target = try surface.copyToTargetGrid(std.testing.allocator);
    defer target.deinit();
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(std.testing.allocator);
    try target.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings(text, row_text.items);
}

test "frame surface writeAnsiBand preserves hard-newline rows" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    const result = try surface.writeAnsiBand(2, 2, "a\nb", .transcript, .same_owner);
    try std.testing.expectEqual(@as(u16, 2), result.rows_touched);
    try std.testing.expectEqual(@as(u21, 'a'), surface.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), surface.cellAt(3, 1).?.codepoint);
}

test "frame surface materialized ANSI-only row matches one-row occupancy" {
    const alloc = std.testing.allocator;
    var shadow = try shadowGrid(alloc, 123, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 123;
    var surface = try FrameSurface.initFromShadow(alloc, plan, shadow);
    defer surface.deinit();

    const band = try AnsiBandWritePlan.resolve(
        surface,
        2,
        1,
        .transcript,
        .same_owner,
        true,
    );
    var controls_only = try surface.feedAnsiBand(band, "\x1b[0m");
    defer controls_only.grid.deinit();
    try std.testing.expectEqual(@as(u16, 0), controls_only.stats.max_row_touched);
    try std.testing.expectEqual(@as(u16, 1), controls_only.grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), controls_only.grid.cursor_col);
    try std.testing.expect(!controls_only.grid.pending_wrap);
    try std.testing.expect(!controls_only.stats.scrolled);

    var materialized = try surface.feedAnsiBand(band, "\x1b[0m\x1b[2K");
    defer materialized.grid.deinit();
    try std.testing.expectEqual(@as(u16, 1), materialized.stats.max_row_touched);
    try std.testing.expectEqual(@as(u16, 1), materialized.grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), materialized.grid.cursor_col);
    try std.testing.expect(!materialized.grid.pending_wrap);
    try std.testing.expect(!materialized.stats.scrolled);

    const result = try surface.writeAnsiBand(
        2,
        1,
        "\x1b[0m\x1b[2K",
        .transcript,
        .same_owner,
    );
    try std.testing.expectEqual(@as(u16, 1), result.rows_touched);
    try std.testing.expectEqual(@as(u16, 2), result.first_row);
    try std.testing.expectEqual(@as(u16, 2), result.last_row);
}

test "frame surface writeAnsiBand fails when footer text touches sentinel row" {
    var shadow = try shadowGrid(std.testing.allocator, 4, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 4;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    try std.testing.expectError(error.AnsiBandOverflow, surface.writeAnsiBand(5, 1, "abcdx", .footer, .same_owner));
}

test "frame surface writeAnsiBandNoWrap clamps printable footer overflow" {
    var shadow = try shadowGrid(std.testing.allocator, 4, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 4;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    _ = try surface.writeAnsiBandNoWrap(5, 1, "abcdx", .footer, .same_owner);
    try std.testing.expectEqual(@as(u21, 'a'), surface.cellAt(5, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'x'), surface.cellAt(5, 4).?.codepoint);
}

test "frame surface draws a row with a link or marks past the engine's limits, unlinked" {
    // From FXC-3348: a footer row with a 5 KB link, such as a server's
    // sign-in address, failed its frame, and fx ended with "out of memory".
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();
    const link = "\x1b]8;;https://example.com/" ++ text_utils.repeat("a", 5 * 1024) ++ "\x1b\\";
    const flood = "e" ++ text_utils.repeat("\u{0301}", 40);
    _ = try surface.writeAnsiBandNoWrap(5, 1, link ++ "ab\x1b]8;;\x1b\\" ++ flood ++ "f", .footer, .same_owner);
    try std.testing.expectEqual(@as(u21, 'a'), surface.cellAt(5, 1).?.codepoint);
    try std.testing.expect(surface.cellAt(5, 1).?.style.eql(.{}));
    try std.testing.expectEqual(@as(u21, 'e'), surface.cellAt(5, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'f'), surface.cellAt(5, 4).?.codepoint);
}

test "a band the terminal engine cannot read ends its frame under its own name, and the trace names why" {
    // From #4644's review: such a band ended fx with "out of memory".
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var shadow = try shadowGrid(alloc, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(alloc, testPlan(.transcript), shadow);
    defer surface.deinit();
    // A CSI with more parameters than the engine reads, which fx never writes.
    const too_many = "\x1b[" ++ text_utils.repeat("1;", 20) ++ "1mab";
    try std.testing.expectError(error.AnsiBandUnreadable, surface.writeAnsiBandNoWrap(5, 1, too_many, .footer, .same_owner));

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    const trace = try reader.interface.allocRemaining(alloc, .limited(64 * 1024));
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "band feed failed err=TooManyCsiParameters") != null);
}

test "frame surface writeAnsiBandNoWrap still rejects hard-newline footer overflow" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    try std.testing.expectError(error.AnsiBandOverflow, surface.writeAnsiBandNoWrap(5, 1, "a\nb", .footer, .same_owner));
}

test "frame surface writeAnsiBand fails when temporary VT scrolls" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    try std.testing.expectError(error.AnsiBandOverflow, surface.writeAnsiBand(5, 1, "a\nb\nc", .footer, .same_owner));
}

test "frame surface remaps OSC 8 hyperlink ids from temporary grid" {
    var shadow = try shadowGrid(std.testing.allocator, 16, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 16;
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    defer surface.deinit();

    _ = try surface.writeAnsiBand(2, 1, "\x1b]8;;https://example.com\x1b\\X\x1b]8;;\x1b\\", .transcript, .same_owner);
    const cell = surface.cellAt(2, 1).?;
    try std.testing.expect(cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings("https://example.com", surface.hyperlinkUrl(cell.style.hyperlink_id).?);

    var target = try surface.copyToTargetGrid(std.testing.allocator);
    defer target.deinit();
    const target_cell = target.cellAt(2, 1).?;
    try std.testing.expectEqualStrings("https://example.com", target.hyperlinkUrl(target_cell.style.hyperlink_id).?);
}

test "frame surface retains one wrapped link identity and distinct same-URI links" {
    const alloc = std.testing.allocator;
    var shadow = try shadowGrid(alloc, 16, 6);
    defer shadow.deinit();
    var plan = testPlan(.transcript);
    plan.layout.cols = 16;
    var surface = try FrameSurface.initFromShadow(alloc, plan, shadow);
    defer surface.deinit();

    const first = "\x1b]8;id=fx-1;https://example.com\x1b\\";
    const second = "\x1b]8;id=fx-2;https://example.com\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    _ = try surface.writeAnsiBand(2, 2, first ++ "first" ++ close ++
        "\x1b[2;1H" ++ first ++ "second" ++ close, .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, second ++ "third" ++ close, .transcript, .same_owner);

    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();
    const first_id = target.cellAt(2, 1).?.style.hyperlink_id;
    try std.testing.expectEqual(first_id, target.cellAt(3, 1).?.style.hyperlink_id);
    try std.testing.expect(first_id != target.cellAt(4, 1).?.style.hyperlink_id);
    try std.testing.expectEqualStrings("id=fx-1", target.hyperlinkParams(first_id).?);
    try std.testing.expectEqualStrings("id=fx-2", target.hyperlinkParams(target.cellAt(4, 1).?.style.hyperlink_id).?);
}

test "frame surface preserves authoritative hyperlink ids and unused pool slots" {
    var shadow = try shadowGrid(std.testing.allocator, 16, 6);
    defer shadow.deinit();
    try shadow.feed("\x1b]8;;https://unused.example\x1b\\\x1b]8;;\x1b\\");
    try shadow.feed("\x1b[2;1H\x1b]8;;https://active.example\x1b\\X\x1b]8;;\x1b\\");
    try std.testing.expectEqual(@as(usize, 2), shadow.hyperlink_pool.items.len);
    try std.testing.expectEqual(@as(u32, 2), shadow.cellAt(2, 1).?.style.hyperlink_id);

    var plan = testPlan(.transcript);
    plan.layout.cols = 16;
    var surface = try FrameSurface.initFromShadow(
        std.testing.allocator,
        plan,
        shadow,
    );
    defer surface.deinit();
    try surface.retainTranscriptBandFromGrid(shadow, .{ .top = 2, .bottom = 2 });

    const retained = surface.cellAt(2, 1).?;
    try std.testing.expectEqual(@as(u32, 2), retained.style.hyperlink_id);
    try std.testing.expectEqualStrings("https://unused.example", surface.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://active.example", surface.hyperlinkUrl(2).?);

    var target = try surface.copyToTargetGrid(std.testing.allocator);
    defer target.deinit();
    try std.testing.expectEqual(@as(u32, 2), target.cellAt(2, 1).?.style.hyperlink_id);
    try std.testing.expectEqualStrings("https://unused.example", target.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://active.example", target.hyperlinkUrl(2).?);
}

test "frame surface rejects invalid authoritative hyperlink ids" {
    var preserved = try shadowGrid(std.testing.allocator, 8, 6);
    defer preserved.deinit();
    preserved.cells[0].style.hyperlink_id = 1;
    try std.testing.expectError(
        error.MissingHyperlinkResource,
        FrameSurface.initFromShadow(
            std.testing.allocator,
            testPlan(.transcript),
            preserved,
        ),
    );

    var retained = try shadowGrid(std.testing.allocator, 8, 6);
    defer retained.deinit();
    retained.cells[8].style.hyperlink_id = 1;
    var surface = try FrameSurface.initFromShadow(
        std.testing.allocator,
        testPlan(.transcript),
        retained,
    );
    defer surface.deinit();
    try std.testing.expectError(
        error.MissingHyperlinkResource,
        surface.retainTranscriptBandFromGrid(retained, .{ .top = 2, .bottom = 2 }),
    );
}

test "frame surface rejects invalid authoritative combining suffix ids" {
    var preserved = try shadowGrid(std.testing.allocator, 8, 6);
    defer preserved.deinit();
    preserved.cells[0].combining_suffix_id = 1;

    try std.testing.expectError(
        error.MissingCombiningSuffixResource,
        FrameSurface.initFromShadow(
            std.testing.allocator,
            testPlan(.transcript),
            preserved,
        ),
    );
}

test "frame surface validates wide cell trailing cells" {
    var shadow = try shadowGrid(std.testing.allocator, 8, 6);
    defer shadow.deinit();
    var surface = try FrameSurface.initFromShadow(std.testing.allocator, testPlan(.transcript), shadow);
    defer surface.deinit();

    _ = try surface.writeAnsiBand(2, 1, "漢", .transcript, .same_owner);
    try std.testing.expectEqual(@as(u8, 2), surface.cellAt(2, 1).?.width);
    try std.testing.expectEqual(@as(u8, 0), surface.cellAt(2, 2).?.width);
    try surface.validate();
}

/// Raw transcript bytes with every style a renderer writes: emphasis,
/// indexed, 256 and truecolor, OSC 8 links closed by ST and by BEL, wide
/// runes, a row that wraps, and sequences that are not styles.
const presented_raw_document =
    "\x1b[1mbold\x1b[22m \x1b[3mitalic\x1b[23m \x1b[4munder\x1b[24m\r\n" ++
    "\x1b[2;9mdim strike\x1b[0m \x1b[7mrev\x1b[27m\r\n" ++
    "\x1b[31mred \x1b[38;5;75mblue\x1b[39m \x1b[38;2;10;20;30;48;2;1;2;3mtrue\x1b[0m\r\n" ++
    "\x1b[4;38;5;75m\x1b]8;;https://example.com/a\x1b\\link\x1b]8;;\x1b\\\x1b[0m and \x1b]8;id=7;https://b.example\x07bel\x1b]8;;\x07\r\n" ++
    "\x1b[48;5;236m界界 wide\x1b[K\x1b[0m\r\n" ++
    "\x1b[1;38;5;255mthis row is longer than the screen is wide and wraps\x1b[0m\r\n" ++
    "\x1b[?7lplain \x1b[2Ktext\x1b[?7h";

fn expectNoStyleSequence(bytes: []const u8) !void {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |escape| : (index = escape + 1) {
        try std.testing.expect(!std.mem.startsWith(u8, bytes[escape..], "\x1b]8;"));
        var end = escape + 2;
        if (escape + 1 >= bytes.len or bytes[escape + 1] != '[') continue;
        while (end < bytes.len and (std.ascii.isDigit(bytes[end]) or bytes[end] == ';' or bytes[end] == ':')) end += 1;
        try std.testing.expect(end >= bytes.len or bytes[end] != 'm');
    }
}

test "a neutral frame's raw bytes give every cell the style presentedStyle gives it" {
    const alloc = std.testing.allocator;
    var presented: std.Io.Writer.Allocating = .init(alloc);
    defer presented.deinit();
    _ = try writePresented(&presented.writer, .neutral, presented_raw_document, presented_raw_document.len);
    try expectNoStyleSequence(presented.written());

    var raw = try vt_emulator.Grid.init(alloc, 20, 10);
    defer raw.deinit();
    try raw.feed(presented_raw_document);
    var neutral = try vt_emulator.Grid.init(alloc, 20, 10);
    defer neutral.deinit();
    try neutral.feed(presented.written());

    var styled_cells: usize = 0;
    var linked_cells: usize = 0;
    var wide_cells: usize = 0;
    for (raw.cells, neutral.cells) |raw_cell, neutral_cell| {
        if (!raw_cell.style.eql(.{})) styled_cells += 1;
        if (raw_cell.style.hyperlink_id != 0) linked_cells += 1;
        if (raw_cell.width == 2) wide_cells += 1;
        try std.testing.expectEqual(raw_cell.codepoint, neutral_cell.codepoint);
        try std.testing.expectEqual(raw_cell.width, neutral_cell.width);
        try std.testing.expect(presentedStyle(.neutral, raw_cell.style).eql(neutral_cell.style));
    }
    // The document styles cells, links some, and has wide runes and a wrap.
    try std.testing.expect(styled_cells > 40);
    try std.testing.expectEqual(@as(usize, 7), linked_cells);
    try std.testing.expectEqual(@as(usize, 2), wide_cells);
    try std.testing.expectEqual(raw.cursor_row, neutral.cursor_row);
    try std.testing.expectEqual(raw.cursor_col, neutral.cursor_col);
    try std.testing.expectEqual(raw.autowrap, neutral.autowrap);
}

test "raw bytes split anywhere are presented as the whole, and split where the raw bytes split" {
    const alloc = std.testing.allocator;
    defer vt_emulator.colors_enabled = true;
    for ([_]FramePresentation{ .styled, .neutral }) |presentation| for ([_]bool{ true, false }) |colors| {
        vt_emulator.colors_enabled = colors;
        var whole: std.Io.Writer.Allocating = .init(alloc);
        defer whole.deinit();
        _ = try writePresented(&whole.writer, presentation, presented_raw_document, presented_raw_document.len);
        var previous_split: usize = 0;
        for (0..presented_raw_document.len + 1) |mark| {
            var split: std.Io.Writer.Allocating = .init(alloc);
            defer split.deinit();
            const split_at = try writePresented(&split.writer, presentation, presented_raw_document, mark);
            // A skip cut inside a sequence still writes one whole document.
            try std.testing.expectEqualStrings(whole.written(), split.written());
            try std.testing.expect(split_at >= previous_split and split_at <= split.written().len);
            previous_split = split_at;
            // What the bytes before the split show is what the raw bytes
            // before the split show, through the same presentation.
            var head: std.Io.Writer.Allocating = .init(alloc);
            defer head.deinit();
            _ = try writePresented(&head.writer, presentation, presented_raw_document[0..mark], mark);
            if (presentation == .neutral) try expectNoStyleSequence(split.written()[0..split_at]);
            try std.testing.expect(std.mem.startsWith(u8, head.written(), split.written()[0..split_at]));
        }
        if (presentation == .styled and colors) try std.testing.expectEqualStrings(presented_raw_document, whole.written());
    };
}
