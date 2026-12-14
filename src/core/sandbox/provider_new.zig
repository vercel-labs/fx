//! `fx sandbox provider new <name> [--force]` — writes a POSIX shell provider
//! template to `<fx_home>/sandbox/providers/fx-sandbox-<name>` (mode 0700).
//!
//! Refuses unsafe names (anything outside `[a-z0-9][a-z0-9-]*`, length 1..63,
//! or the reserved built-in name `"vercel"`), refuses to overwrite without
//! `--force`, and refuses symlink or non-regular targets even with `--force`.
const std = @import("std");
const builtin = @import("builtin");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const resolve_mod = @import("provider_resolve.zig");
const state = @import("state.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
pub const IoCallbacks = sync.IoCallbacks;

const placeholder_token = "__PROVIDER_NAME__";
const usage_line = "usage: fx sandbox provider new <name> [--force]\n";

pub noinline fn executeNew(
    alloc: Allocator,
    fx_home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var force = false;
    var name_opt: ?[]const u8 = null;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox provider new: unknown flag\n" ++ usage_line);
        return 2;
    }) |item| switch (item) {
        .positional => |arg| {
            if (name_opt != null) {
                sync.writeErr(cb, "fx sandbox provider new: expected one <name> argument\n" ++ usage_line);
                return 2;
            }
            name_opt = arg;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .force => force = true,
            else => {
                sync.writeErr(cb, "fx sandbox provider new: unsupported flag\n" ++ usage_line);
                return 2;
            },
        },
    };

    const name = name_opt orelse {
        sync.writeErr(cb, "fx sandbox provider new: <name> is required\n" ++ usage_line);
        return 2;
    };

    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return 125;
    }

    if (!isCreatableProviderName(name)) {
        if (std.mem.eql(u8, name, resolve_mod.builtin_vercel_name)) {
            sync.writeErr(cb, "fx sandbox provider new: 'vercel' is built in; choose another provider name\n");
        } else {
            sync.writeErr(cb, "fx sandbox provider new: invalid provider name; use 1-63 lowercase letters, digits, or hyphens starting with a letter or digit\n");
        }
        return 2;
    }

    if (fx_home.len == 0) {
        sync.writeErr(cb, "fx sandbox provider new: could not resolve profile directory\n");
        return 1;
    }

    const file_name = try arena.print("{s}{s}", .{ resolve_mod.env_prefix, name });
    const display_root = profile_paths.displayRoot();
    const display_path = try arena.print("{s}/sandbox/providers/{s}", .{ display_root, file_name });
    const rendered = try renderTemplate(arena, cold_blob.sandbox_provider_template.slice(0), name);

    const write_outcome = writeProviderScript(arena, fx_home, file_name, rendered, force) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            sync.writeErrFmt(arena, cb, "fx: could not write {f}: {s}\n", .{ text_utils.terminalSafe(display_path), @errorName(err) });
            return 1;
        },
    };

    switch (write_outcome) {
        .written => {
            const msg = try arena.print(
                "fx: wrote {s} from the provider template\n" ++
                    "Next steps:\n" ++
                    "  1. Fill in the methods marked TODO (never put API keys in the script or config).\n" ++
                    "  2. Test it: fx sandbox provider test {s}\n" ++
                    "  3. After all required checks pass and the user agrees, set \"provider\": \"{s}\" in {s}/sandbox/config.json.\n",
                .{ display_path, name, name, display_root },
            );
            try cb.write_stdout(cb.ctx, msg);
            return 0;
        },
        .already_exists => {
            sync.writeErrFmt(arena, cb, "fx: {f} already exists; pass --force to overwrite.\n", .{text_utils.terminalSafe(display_path)});
            return 1;
        },
        .unsafe_target => {
            sync.writeErrFmt(arena, cb, "fx: refusing to write {f}: target is a symlink or non-regular file.\n", .{text_utils.terminalSafe(display_path)});
            return 1;
        },
    }
}

pub fn isCreatableProviderName(name: []const u8) bool {
    if (!resolve_mod.isValidProviderShortName(name)) return false;
    if (std.mem.eql(u8, name, resolve_mod.builtin_vercel_name)) return false;
    return true;
}

/// Replaces every `__PROVIDER_NAME__` placeholder in `template` with `name`.
/// Caller owns the returned slice in `arena`.
pub fn renderTemplate(arena: Allocator, template: []const u8, name: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var cursor: usize = 0;
    while (std.mem.findPos(u8, template, cursor, placeholder_token)) |pos| {
        out.writer.writeAll(template[cursor..pos]) catch return error.OutOfMemory;
        out.writer.writeAll(name) catch return error.OutOfMemory;
        cursor = pos + placeholder_token.len;
    }
    out.writer.writeAll(template[cursor..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const WriteOutcome = enum {
    written,
    already_exists,
    unsafe_target,
};

fn openFxHomeDir(fx_home: []const u8) !std.Io.Dir {
    const zio = io_mod.getIo();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const resolved = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
    return io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().createDirPath(zio, fx_home);
            fixed.reset();
            const created = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
            return io_mod.openDirAbsoluteNoFollow(created, .{ .iterate = true });
        },
        else => return err,
    };
}

fn writeProviderScript(
    arena: Allocator,
    fx_home: []const u8,
    file_name: []const u8,
    contents: []const u8,
    force: bool,
) !WriteOutcome {
    if (comptime builtin.target.os.tag == .wasi) return error.Unsupported;
    const zio = io_mod.getIo();

    var home_dir = try openFxHomeDir(fx_home);
    defer home_dir.close(zio);
    var sandbox_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox");
    defer sandbox_dir.close();
    var providers_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(sandbox_dir.dir, "providers");
    defer providers_dir.close();

    // Refuse symlink or non-regular target even when `--force` is passed.
    if (providers_dir.dir.statFile(zio, file_name, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file) return .unsafe_target;
        if (!force) return .already_exists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.IsDir, error.SymLinkLoop => return .unsafe_target,
        else => return err,
    }

    if (!force) {
        var file = providers_dir.dir.createFile(zio, file_name, .{
            .exclusive = true,
            .permissions = .fromMode(0o700),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => return .already_exists,
            else => return err,
        };
        var keep = false;
        defer {
            file.close(zio);
            // Remove partially written file on write/chmod failure.
            if (!keep) providers_dir.dir.deleteFile(zio, file_name) catch {};
        }
        try file.writeStreamingAll(zio, contents);
        try file.setPermissions(zio, .fromMode(0o700));
        // Best-effort fsync; contents and 0700 permissions are already written.
        file.sync(zio) catch {};
        keep = true;
        return .written;
    }

    const nonce = state.generateNonce();
    const tmp_name = try arena.print(".{s}.tmp-{s}", .{ file_name, nonce[0..12] });
    var tmp_file = try providers_dir.dir.createFile(zio, tmp_name, .{
        .exclusive = true,
        .permissions = .fromMode(0o700),
    });
    var renamed = false;
    defer {
        // Remove orphaned temp file if write or atomic rename fails.
        if (!renamed) providers_dir.dir.deleteFile(zio, tmp_name) catch {};
    }
    {
        defer tmp_file.close(zio);
        try tmp_file.writeStreamingAll(zio, contents);
        try tmp_file.setPermissions(zio, .fromMode(0o700));
        // Best-effort fsync of temp file before atomic rename.
        tmp_file.sync(zio) catch {};
    }

    // Re-check target immediately before rename to guard against a symlink swap.
    if (providers_dir.dir.statFile(zio, file_name, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file) return .unsafe_target;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.IsDir, error.SymLinkLoop => return .unsafe_target,
        else => return err,
    }

    try std.Io.Dir.rename(providers_dir.dir, tmp_name, providers_dir.dir, file_name, zio);
    renamed = true;
    return .written;
}

const Capture = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    alloc: Allocator,

    fn deinit(self: *Capture) void {
        self.stdout.deinit(self.alloc);
        self.stderr.deinit(self.alloc);
    }

    fn callbacks(self: *Capture) IoCallbacks {
        return .{
            .ctx = self,
            .write_stdout = writeOut,
            .write_stderr = writeErr,
        };
    }

    fn writeOut(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        try self.stdout.appendSlice(self.alloc, bytes);
    }

    fn writeErr(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        try self.stderr.appendSlice(self.alloc, bytes);
    }
};

test "isCreatableProviderName enforces safe short names and reserves vercel" {
    try std.testing.expect(isCreatableProviderName("demo"));
    try std.testing.expect(isCreatableProviderName("e2b"));
    try std.testing.expect(isCreatableProviderName("my-cloud-2"));
    try std.testing.expect(!isCreatableProviderName("vercel"));
    try std.testing.expect(!isCreatableProviderName(""));
    try std.testing.expect(!isCreatableProviderName("../evil"));
    try std.testing.expect(!isCreatableProviderName("a/b"));
    try std.testing.expect(!isCreatableProviderName("BadName"));
    try std.testing.expect(!isCreatableProviderName("-dash"));
    try std.testing.expect(!isCreatableProviderName("a;id"));
}

test "executeNew writes 0700 script, refuses overwrite without --force, overwrites with --force, and refuses symlinks" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(fx_home);

    // Gate off -> exit 125.
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, false, &.{"demo"}, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 125), code);
    }

    // Unsafe name -> exit 2.
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, true, &.{"../bad"}, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 2), code);
    }

    // Valid name -> writes 0700 script with name substituted and prints next steps.
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, true, &.{"demo"}, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.find(u8, cap.stdout.items, "fx-sandbox-demo") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.items, "fx sandbox provider test demo") != null);
    }

    const script_path = try std.Io.Dir.path.join(alloc, &.{ fx_home, "sandbox", "providers", "fx-sandbox-demo" });
    defer alloc.free(script_path);
    const st = try std.Io.Dir.cwd().statFile(zio, script_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, st.kind);
    try std.testing.expectEqual(@as(u32, 0o700), st.permissions.toMode() & 0o777);

    // Second run without --force -> exit 1.
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, true, &.{"demo"}, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.find(u8, cap.stderr.items, "--force") != null);
    }

    // Second run with --force -> exit 0.
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, true, &.{ "demo", "--force" }, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // Symlink target refused even with --force.
    try tmp.dir.writeFile(zio, .{ .sub_path = "victim.txt", .data = "keep" });
    const victim_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "victim.txt");
    defer alloc.free(victim_path);
    const link_path = try std.Io.Dir.path.join(alloc, &.{ fx_home, "sandbox", "providers", "fx-sandbox-sym" });
    defer alloc.free(link_path);
    try std.Io.Dir.cwd().symLink(zio, victim_path, link_path, .{});
    {
        var cap: Capture = .{ .alloc = alloc };
        defer cap.deinit();
        const code = try executeNew(alloc, fx_home, true, &.{ "sym", "--force" }, cap.callbacks());
        try std.testing.expectEqual(@as(u8, 1), code);
    }
}
