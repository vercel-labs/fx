//! The theme fx's terminals draw with, for the whole process: the one the
//! screen applied last, and where it came from. The theme types, the builtin
//! themes and the parser stay in the `shared` module (`theme.zig`), which
//! holds no state; libfx reads no theme (plan row L18g-7).
const std = @import("std");
const debug_trace = @import("shared").debug_trace;
const shared_theme = @import("shared").theme;
const text_utils = @import("shared").text_utils;

const Theme = shared_theme.Theme;

/// The theme currently applied to the process. Code that words a row for the
/// screen reads its colors through `current()`; the screen calls `activate`
/// whenever it applies a theme.
var active_theme: Theme = shared_theme.fx_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

/// Where the active theme came from: the configured custom theme file key (so
/// live terminal flips can re-resolve it), and whether a light/dark variant is
/// pinned by configuration. Recorded once at startup by the app lifecycle.
/// The name is copied into bounded internal storage: callers never donate
/// memory, and the bound matches loadNamed's validation.
var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var variant_pinned: bool = false;

pub fn setSource(name: ?[]const u8, pinned: bool) void {
    source_name_set = false;
    source_name_len = 0;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memcpy(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    variant_pinned = pinned;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn variantPinned() bool {
    return variant_pinned;
}

test "activate switches the current theme that rows are styled with" {
    const previous = current();
    defer activate(previous);
    activate(shared_theme.fx_light);
    try std.testing.expectEqualStrings("fx-light", current().name);
    activate(shared_theme.fx_dark);
    try std.testing.expectEqualStrings("fx-dark", current().name);
}

test "theme source copies the configured name and pin for live re-resolution" {
    defer setSource(null, false);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(!variantPinned());

    // The donor buffer may be freed right after setSource; the source state
    // must not dangle (startup state is deinited before the event loop).
    const donated = try std.testing.allocator.dupe(u8, "cursor-dark");
    setSource(donated, false);
    std.testing.allocator.free(donated);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);
    try std.testing.expect(!variantPinned());

    setSource(null, true);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(variantPinned());

    const too_long = text_utils.repeat("x", 65);
    setSource(too_long, false);
    try std.testing.expect(sourceName() == null);
}
