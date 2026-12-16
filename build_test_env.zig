//! The tmux environment every test run gets, so that no test reaches the
//! developer's tmux server. build.zig's `runTests` gives it to each test run,
//! and its `refuseTestRunsWithTmux` stops the build at a test run that
//! `keepsTmux` says has another.

const std = @import("std");

/// The variables a test run never gets: they name the tmux server and pane
/// the build was started in.
pub const removed = [_][]const u8{ "TMUX", "TMUX_PANE" };

/// The folder where tmux puts the servers a test reaches, relative to the
/// test's working folder as std.testing.tmpDir's is. tmux fails when it is
/// missing, and never finds the server the build was started in.
pub const tmux_tmpdir = ".zig-cache";

/// Whether a test run's environment `environ` keeps the developer's tmux: it
/// passes on a variable in `removed`, or gives tmux a TMUX_TMPDIR other than
/// `tmux_tmpdir`. A run that never set its environment (null) inherits the
/// build's own, and a run that set any variable starts from a copy of the
/// build's own, so a TMUX_TMPDIR in it can be the developer's.
pub fn keepsTmux(environ: ?*const std.process.Environ.Map) bool {
    const map = environ orelse return true;
    for (removed) |name| {
        if (map.contains(name)) return true;
    }
    const dir = map.get("TMUX_TMPDIR") orelse return true;
    return !std.mem.eql(u8, dir, tmux_tmpdir);
}

test "a test run keeps the developer's tmux unless it drops TMUX and TMUX_PANE and sets TMUX_TMPDIR to the cache folder" {
    var map: std.process.Environ.Map = .init(std.testing.allocator);
    defer map.deinit();
    try std.testing.expect(keepsTmux(null));
    try std.testing.expect(keepsTmux(&map));
    // The environment runTests gives a run.
    try map.put("TMUX_TMPDIR", tmux_tmpdir);
    try std.testing.expect(!keepsTmux(&map));
    // A run that set another variable and kept the developer's TMUX_TMPDIR
    // from the build's environment (#4557 deep review).
    try map.put("TMUX_TMPDIR", "/tmp/developer");
    try std.testing.expect(keepsTmux(&map));
    try map.put("TMUX_TMPDIR", tmux_tmpdir);
    for (removed) |name| {
        try map.put(name, "/tmp/tmux-1000/default,1,0");
        try std.testing.expect(keepsTmux(&map));
        try std.testing.expect(map.swapRemove(name));
    }
    try std.testing.expect(!keepsTmux(&map));
}
