const std = @import("std");
const io_mod = @import("../shared/io.zig");
const child_env = @import("../child_env/child_env.zig");

const Allocator = std.mem.Allocator;
const session_id_random_bytes: usize = 9;
const session_id_encoded_bytes = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(session_id_random_bytes);
const terminal_session_id_prefix = "shell-";
const terminal_session_id_random_bytes: usize = 16;

pub fn sessionDirPath(alloc: Allocator, sessions_dir: []const u8, session_id: []const u8) ![]u8 {
    try validateSessionId(session_id);
    return std.Io.Dir.path.join(alloc, &.{ sessions_dir, session_id });
}

/// The sessions v2 root inside the v1 sessions folder. No v1 id can take
/// this name in any case (macOS folders are case-insensitive by default),
/// so every scan of the v1 folder skips it and no v1 path reaches it.
pub const sessions_v2_dir = "v2";

/// The longest session id, in bytes.
pub const max_session_id_bytes = 255;

pub fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > max_session_id_bytes or
        std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..") or
        std.ascii.eqlIgnoreCase(session_id, sessions_v2_dir))
    {
        return error.InvalidSessionId;
    }
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidSessionId;
        }
    }
}

/// The chat of the outer fx, when a command of another fx started this fx:
/// the `FX_SESSION_ID` that `environment` holds, if it is a session id.
/// `environment` is the one a program starts from; null means fx's own, the
/// environment this fx started with. Null for an fx that no other fx
/// started. Every program and hook of this fx gets it as
/// `FX_PARENT_SESSION_ID` (`child_env.Identity.parent_session_id`).
/// Borrows from `environment`, or from fx's own.
pub fn outerChat(environment: ?*const std.process.Environ.Map) ?[]const u8 {
    const inherited = if (environment) |map| map.get(child_env.session_id_name) else io_mod.getenv(child_env.session_id_name);
    const id = inherited orelse return null;
    validateSessionId(id) catch return null;
    return id;
}

/// The ID of the session a folder names, for `--resume <folder>`. The folder
/// must sit directly in `sessions_v2_root` and be a folder, not a link to
/// one. The path above its last part is walked by the kernel, `..` and links
/// included, as `cd -P` would, so a path that leaves that folder is refused;
/// a last part of `..` is walked with the rest. The caller owns the ID.
pub fn sessionIdFromFolder(alloc: Allocator, sessions_v2_root: []const u8, folder: []const u8) error{ NotSessionFolder, OutOfMemory }![]u8 {
    const root = folderPath(alloc, sessions_v2_root) catch |err| return mapRealpathError(err);
    defer alloc.free(root);
    const trimmed = withoutTrailingSelf(folder);
    // A last part of `..` names the folder above the one before it, so the
    // whole path is walked, and the result's last part is a folder's own name.
    const last_is_up = std.mem.eql(u8, std.Io.Dir.path.basename(trimmed), "..");
    const walk = if (last_is_up) trimmed else std.Io.Dir.path.dirname(trimmed) orelse return error.NotSessionFolder;
    const walked = folderPath(alloc, walk) catch |err| return mapRealpathError(err);
    defer alloc.free(walked);
    const parent = if (last_is_up) std.Io.Dir.path.dirname(walked) orelse return error.NotSessionFolder else walked;
    const id = std.Io.Dir.path.basename(if (last_is_up) walked else trimmed);
    validateSessionId(id) catch return error.NotSessionFolder;
    if (!std.mem.eql(u8, parent, root)) return error.NotSessionFolder;
    // The folder's own name is the session's. Only the folders above it may
    // be links: a link in its place names another folder, which the store
    // refuses to open as a session (D67), so it is not followed.
    var entry = std.Io.Dir.cwd().openDir(io_mod.getIo(), root, .{}) catch return error.NotSessionFolder;
    defer entry.close(io_mod.getIo());
    const st = entry.statFile(io_mod.getIo(), id, .{ .follow_symlinks = false }) catch return error.NotSessionFolder;
    if (st.kind != .directory) return error.NotSessionFolder;
    return alloc.dupe(u8, id);
}

/// The path of the folder `path` names, as the kernel opens it. The kernel
/// walks `..` and links as `cd -P` does; libc's realpath does not on macOS,
/// where it drops `<file>/..` as text. The caller owns the path.
fn folderPath(alloc: Allocator, path: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io_mod.getIo(), path, .{});
    defer dir.close(io_mod.getIo());
    return io_mod.dirRealpathAlloc(alloc, dir, "");
}

/// `path` without its trailing `/` and `/.` parts, which name the same folder.
fn withoutTrailingSelf(path: []const u8) []const u8 {
    var rest = path;
    while (rest.len > 1) {
        if (std.mem.endsWith(u8, rest, "/")) {
            rest = rest[0 .. rest.len - 1];
        } else if (std.mem.endsWith(u8, rest, "/.")) {
            rest = rest[0 .. rest.len - 2];
        } else break;
    }
    return rest;
}

fn mapRealpathError(err: anyerror) error{ NotSessionFolder, OutOfMemory } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.NotSessionFolder;
}

/// A fresh id: 9 random bytes as base64url. It never starts with `-`, so no
/// command reads it as a flag, as `fx session` reads an id that starts with
/// `--`. The caller owns the id.
pub fn generateSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [session_id_random_bytes]u8 = undefined;
    const id = try alloc.alloc(u8, session_id_encoded_bytes);
    while (true) {
        io_mod.getIo().random(&random_bytes);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(id, &random_bytes);
        if (id[0] != '-') return id;
    }
}

pub fn generateTerminalSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [terminal_session_id_random_bytes]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(random_bytes.len);
    const id = try alloc.alloc(u8, terminal_session_id_prefix.len + encoded_len);
    @memcpy(id[0..terminal_session_id_prefix.len], terminal_session_id_prefix);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(
        id[terminal_session_id_prefix.len..],
        &random_bytes,
    );
    return id;
}

test "generated session id is a compact url-safe token" {
    const id = try generateSessionId(std.testing.allocator);
    defer std.testing.allocator.free(id);

    try std.testing.expectEqual(@as(usize, 12), id.len);
    try validateSessionId(id);
    for (id) |byte| {
        try std.testing.expect(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_');
    }

    try validateSessionId("1786460757753-1786460757753277000-ef75d8fd94fdab1");
}

test "a generated session id never starts with a dash" {
    // One random id in 64 would start with `-`.
    for (0..4096) |_| {
        const id = try generateSessionId(std.testing.allocator);
        defer std.testing.allocator.free(id);
        try std.testing.expect(id[0] != '-');
    }
}

test "generated terminal session id is compact and path safe" {
    const id = try generateTerminalSessionId(std.testing.allocator);
    defer std.testing.allocator.free(id);

    try std.testing.expectEqual(terminal_session_id_prefix.len + 22, id.len);
    try std.testing.expect(std.mem.startsWith(u8, id, terminal_session_id_prefix));
    try validateSessionId(id);
}

test "session directory path rejects unsafe ids" {
    const alloc = std.testing.allocator;
    inline for (.{ "", ".", "..", "../outside", "/tmp/outside", "nested/session", "nested\\session" }) |id| {
        try std.testing.expectError(error.InvalidSessionId, sessionDirPath(alloc, "/tmp/sessions", id));
    }

    const unsupported = [_]u8{ 0xff, 'a' };
    try std.testing.expectError(
        error.InvalidSessionId,
        sessionDirPath(alloc, "/tmp/sessions", &unsupported),
    );

    var too_long: [256]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expectError(
        error.InvalidSessionId,
        sessionDirPath(alloc, "/tmp/sessions", &too_long),
    );

    const dotted = try sessionDirPath(alloc, "/tmp/sessions", "session.v3");
    defer alloc.free(dotted);
    try std.testing.expectEqualStrings("/tmp/sessions/session.v3", dotted);
    inline for (.{
        ".hidden-session",
        "session..branch",
        "last",
        "resume",
    }) |id| {
        const valid = try sessionDirPath(alloc, "/tmp/sessions", id);
        alloc.free(valid);
    }

    const nul_id = [_]u8{ 'a', 0, 'b' };
    try std.testing.expectError(
        error.InvalidSessionId,
        sessionDirPath(alloc, "/tmp/sessions", &nul_id),
    );

    var max_id: [255]u8 = undefined;
    @memset(&max_id, 'a');
    const maximum = try sessionDirPath(alloc, "/tmp/sessions", &max_id);
    defer alloc.free(maximum);
    try std.testing.expect(std.mem.endsWith(u8, maximum, &max_id));
}

test "the sessions v2 root is never a v1 session id" {
    try std.testing.expectError(error.InvalidSessionId, validateSessionId(sessions_v2_dir));
    try std.testing.expectError(error.InvalidSessionId, validateSessionId("V2"));
    try validateSessionId("v2x");
}

test "the outer chat is the session id fx started with, and nothing else is" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    io_mod.setEnvironMap(&environment);
    defer io_mod.resetEnvironForTest();

    // An fx that no other fx started has none, whatever outer chat it inherited.
    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");
    try std.testing.expect(outerChat(null) == null);

    try environment.put("FX_SESSION_ID", "outer-chat_1.a");
    try std.testing.expectEqualStrings("outer-chat_1.a", outerChat(null).?);

    // A value that is not a session id names no chat: a subagent's path, a
    // path out of the sessions folder, or nothing at all.
    for ([_][]const u8{ "chat-1/reviewer", "..", "v2", "", "bad id" }) |value| {
        try environment.put("FX_SESSION_ID", value);
        try std.testing.expect(outerChat(null) == null);
    }

    // A program's own starting environment, when given, names the outer
    // chat, and fx's own does not count.
    try environment.put("FX_SESSION_ID", "fx-own-chat");
    var start = std.process.Environ.Map.init(std.testing.allocator);
    defer start.deinit();
    try std.testing.expect(outerChat(&start) == null);
    try start.put("FX_SESSION_ID", "start-chat");
    try std.testing.expectEqualStrings("start-chat", outerChat(&start).?);
    try start.put("FX_SESSION_ID", "bad/id");
    try std.testing.expect(outerChat(&start) == null);
}

test "a session folder gives its id, with or without a trailing slash" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "sessions/v2/session-123");
    const v2 = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v2");
    defer alloc.free(v2);
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v2/session-123");
    defer alloc.free(folder);

    const id = try sessionIdFromFolder(alloc, v2, folder);
    defer alloc.free(id);
    try std.testing.expectEqualStrings("session-123", id);

    const with_slash = try alloc.print("{s}/", .{folder});
    defer alloc.free(with_slash);
    const slashed = try sessionIdFromFolder(alloc, v2, with_slash);
    defer alloc.free(slashed);
    try std.testing.expectEqualStrings("session-123", slashed);
}

test "a session folder named through `..` gives its id as the file system resolves it, not as the text reads" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions/v2/session-123/sub");
    try tmp.dir.createDirPath(io, "outside/session-123");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = "" });
    // Links whose `..` goes to another folder than the text says.
    tmp.dir.symLink(io, "../../outside/session-123", "sessions/v2/escape", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(io, "sessions/v2/session-123", "into-v2", .{ .is_directory = true });
    try tmp.dir.symLink(io, "sessions/v2/session-123/sub", "into-sub", .{ .is_directory = true });
    const v2 = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v2");
    defer alloc.free(v2);
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);

    // `escape/..` is `outside`, `missing/..` and `index.jsonl/..` name no
    // folder, and `session-123/..` is `v2` itself.
    for ([_][]const u8{ "escape/../session-123", "missing/../session-123", "index.jsonl/../session-123", "session-123/..", "missing/.." }) |rest| {
        const path = try alloc.print("{s}/{s}", .{ v2, rest });
        defer alloc.free(path);
        if (sessionIdFromFolder(alloc, v2, path)) |id| {
            defer alloc.free(id);
            std.debug.print("{s} gave {s}\n", .{ rest, id });
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.NotSessionFolder, err);
    }
    // `into-v2/..` is `v2`, so this names session-123, and so do a trailing
    // `/.` and `//`, and a `..` after a folder in it, or after a link to one.
    for ([_][]const u8{ "into-v2/../session-123", "sessions/v2/session-123/.", "sessions/v2/session-123//", "sessions/v2/session-123/./", "sessions/v2/session-123/sub/..", "sessions/v2/session-123/sub/../", "into-sub/.." }) |rest| {
        const path = try alloc.print("{s}/{s}", .{ top, rest });
        defer alloc.free(path);
        const id = try sessionIdFromFolder(alloc, v2, path);
        defer alloc.free(id);
        try std.testing.expectEqualStrings("session-123", id);
    }
}

test "a folder that is not a session folder in the profile is refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "sessions/v2/session-123");
    try tmp.dir.createDirPath(io_mod.getIo(), "sessions/v2/bad name");
    try tmp.dir.createDirPath(io_mod.getIo(), "sessions/v1/session-456");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside/session-789");
    tmp.dir.symLink(io_mod.getIo(), "../../outside/session-789", "sessions/v2/escape", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    // A link to another session's folder names that folder, not a session
    // of its own: the store refuses to open a linked session folder (D67).
    try tmp.dir.symLink(io_mod.getIo(), "session-123", "sessions/v2/alias-123", .{ .is_directory = true });

    const v2 = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v2");
    defer alloc.free(v2);
    const sibling = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v1/session-456");
    defer alloc.free(sibling);
    const outside = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "outside/session-789");
    defer alloc.free(outside);
    const bad_name = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sessions/v2/bad name");
    defer alloc.free(bad_name);
    const escape = try alloc.print("{s}/escape", .{v2});
    defer alloc.free(escape);
    const dotdot = try alloc.print("{s}/session-123/../../../outside/session-789", .{v2});
    defer alloc.free(dotdot);
    const missing = try alloc.print("{s}/missing-123", .{v2});
    defer alloc.free(missing);
    const alias = try alloc.print("{s}/alias-123", .{v2});
    defer alloc.free(alias);

    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, v2));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, sibling));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, outside));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, escape));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, dotdot));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, missing));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, bad_name));
    try std.testing.expectError(error.NotSessionFolder, sessionIdFromFolder(alloc, v2, alias));
}
