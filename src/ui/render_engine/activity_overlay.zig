pub const ActivityPlacement = union(enum) {
    const Transient = struct {
        row: u16,
        row_count: u16 = 1,
        gap_above_rows: u16,
        footer_clearance_rows: u16 = 0,
        tool_row: ?u16 = null,
    };

    none,
    transient_row: Transient,

    pub fn reservedFooterRows(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.footer_clearance_rows,
            .none => 0,
        };
    }

    pub fn reservedTopRow(self: ActivityPlacement) ?u16 {
        return switch (self) {
            .transient_row => |activity| {
                const first_row = activity.tool_row orelse activity.row;
                if (first_row <= activity.gap_above_rows) return 1;
                return first_row - activity.gap_above_rows;
            },
            .none => null,
        };
    }

    pub fn transcriptReservationRows(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.gap_above_rows +| (activity.row -| (activity.tool_row orelse activity.row)) +| activity.row_count +| activity.footer_clearance_rows,
            .none => 0,
        };
    }

    pub fn row(self: ActivityPlacement) ?u16 {
        return switch (self) {
            .transient_row => |activity| activity.row,
            .none => null,
        };
    }

    pub fn primaryRowCount(self: ActivityPlacement) u16 {
        return switch (self) {
            .transient_row => |activity| activity.row_count,
            .none => 0,
        };
    }

    pub fn toolRow(self: ActivityPlacement) ?u16 {
        return switch (self) {
            .transient_row => |activity| activity.tool_row,
            .none => null,
        };
    }
};
