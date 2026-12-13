//! What the bytes after a paste's end marker were, by kind and never by content, so the trace can say why a
//! paste dropped them (`paste_framing.State`): whole terminal reports, such as a cursor position, a color
//! scheme report, a device attributes reply, or an OSC reply, or other bytes, such as keys a person typed or
//! text after an end marker inside the clipboard. Every suffix byte is dropped either way; the shape only
//! reports it.

const std = @import("std");

pub const Shape = struct {
    /// Bytes of whole terminal reports.
    report_bytes: usize = 0,
    /// Whole terminal reports.
    reports: usize = 0,
    /// Every other byte, including an escape sequence that is not a report or did not end.
    other_bytes: usize = 0,
    state: State = .ground,
    /// Bytes of the escape sequence being read.
    pending: usize = 0,
    /// The first parameter byte of a CSI sequence, which tells a private reply (`?`, `>`) from a key.
    csi_prefix: u8 = 0,
    /// Whether a CSI sequence held an intermediate `$`, as a DECRQM reply does.
    csi_dollar: bool = false,
    csi_params: usize = 0,

    const State = enum { ground, escape, csi, string, string_escape };

    pub fn feed(self: *Shape, byte: u8) void {
        switch (self.state) {
            .ground => if (byte == 0x1b) self.begin(.escape) else {
                self.other_bytes += 1;
            },
            .escape => {
                self.pending += 1;
                switch (byte) {
                    '[' => {
                        self.state = .csi;
                        self.csi_prefix = 0;
                        self.csi_dollar = false;
                        self.csi_params = 0;
                    },
                    ']', 'P' => self.state = .string,
                    else => self.endOther(),
                }
            },
            .csi => {
                self.pending += 1;
                if (byte >= 0x40 and byte <= 0x7e) return self.endCsi(byte);
                if (byte == '$') self.csi_dollar = true;
                if (self.csi_params == 0) self.csi_prefix = byte;
                self.csi_params += 1;
                if (byte < 0x20 or self.pending > max_sequence_bytes) self.endOther();
            },
            .string => {
                self.pending += 1;
                if (byte == 0x07) return self.endReport();
                if (byte == 0x1b) self.state = .string_escape;
                if (self.pending > max_sequence_bytes) self.endOther();
            },
            .string_escape => {
                self.pending += 1;
                if (byte == '\\') return self.endReport();
                self.state = .string;
            },
        }
    }

    /// The suffix ended: a sequence still open counts as other bytes.
    pub fn finish(self: *Shape) void {
        if (self.state != .ground) self.endOther();
    }

    /// The longest escape sequence the shape follows; a longer one counts as other bytes.
    const max_sequence_bytes = 4096;

    fn begin(self: *Shape, state: State) void {
        self.state = state;
        self.pending = 1;
    }

    fn endCsi(self: *Shape, final: u8) void {
        const private = self.csi_prefix == '?' or self.csi_prefix == '>';
        const report = switch (final) {
            // A cursor position report.
            'R' => true,
            // A private status report, such as the color scheme's `?997;1n`.
            'n' => private,
            // Device attributes.
            'c' => private,
            // A mode report (DECRQM).
            'y' => self.csi_dollar,
            // The keyboard flags kitty reports; a key event has no `?`.
            'u' => self.csi_prefix == '?',
            // Focus in and out.
            'I', 'O' => self.csi_params == 0,
            // A window report.
            't' => self.csi_params > 0,
            else => false,
        };
        if (report) self.endReport() else self.endOther();
    }

    fn endReport(self: *Shape) void {
        self.report_bytes += self.pending;
        self.reports += 1;
        self.reset();
    }

    fn endOther(self: *Shape) void {
        self.other_bytes += self.pending;
        self.reset();
    }

    fn reset(self: *Shape) void {
        self.state = .ground;
        self.pending = 0;
    }
};

fn shapeOf(bytes: []const u8) Shape {
    var shape: Shape = .{};
    for (bytes) |byte| shape.feed(byte);
    shape.finish();
    return shape;
}

test "terminal reports after a paste count apart from typed bytes" {
    const reports = shapeOf("\x1b[?997;1n\x1b[12;40R\x1b[?62;22c\x1b]11;rgb:1111/2222/3333\x1b\\\x1b[?2004;1$y\x1b[?1u\x1b[I");
    try std.testing.expectEqual(@as(usize, 7), reports.reports);
    try std.testing.expectEqual(@as(usize, 0), reports.other_bytes);

    const typed = shapeOf("/version\r\x1b[A\x1b[118;9u\x1b[3~");
    try std.testing.expectEqual(@as(usize, 0), typed.reports);
    try std.testing.expectEqual(@as(usize, 9 + 3 + 8 + 4), typed.other_bytes);

    const mixed = shapeOf("\x1b]5522;type=read:status=DONE\x07x");
    try std.testing.expectEqual(@as(usize, 1), mixed.reports);
    try std.testing.expectEqual(@as(usize, 1), mixed.other_bytes);
}

test "a sequence that never ends counts as other bytes" {
    const open = shapeOf("\x1b[?997;1");
    try std.testing.expectEqual(@as(usize, 0), open.reports);
    try std.testing.expectEqual(@as(usize, 8), open.other_bytes);
    const lone_escape = shapeOf("\x1b");
    try std.testing.expectEqual(@as(usize, 1), lone_escape.other_bytes);
}
