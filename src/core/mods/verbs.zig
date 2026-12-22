//! Shared mod commands. Both `fx mod` / `fx mods` and `/mods` parse, execute,
//! and format output through this module (`RULES.md` R1.4, R4.6).

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const settings_messages = @import("../cli/settings_messages.zig");
const configured_provider = @import("../config/configured_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profiles = @import("../profiles/profiles.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const decision_line = @import("../cli/decision_line.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const themes = @import("../themes/themes.zig");
const mods = @import("mods.zig");
const mcp_config = mods.mcp_config;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const OptionDoc = command_specs.OptionDoc;

pub const Surface = enum {
    cli,
    shell,

    fn prog(s: Surface) []const u8 {
        return switch (s) {
            .cli => "fx mod",
            .shell => "/mods",
        };
    }

    fn progWithArticle(s: Surface) []const u8 {
        return switch (s) {
            .cli => "an fx mod",
            .shell => "a /mods",
        };
    }
};

pub const Verb = enum { list, show, add, update, enable, disable, remove };

const verb_names = [_][]const u8{ "list", "show", "add", "update", "enable", "disable", "remove" };
const shell_apply_note = " Skills, agent profiles, and MCP servers apply now. Model connections and themes apply the next time fx starts.";
const cli_apply_note = " Running fx sessions pick up skills, agent profiles, and MCP servers on their next message. Model connections and themes apply when fx starts.";
const max_scanned_assets: usize = 256;

pub const Command = union(enum) {
    help: ?Verb,
    list: struct { json: bool = false },
    show: struct { name: []const u8, json: bool = false },
    add: struct { source: []const u8, yes: bool = false },
    update: struct { name: ?[]const u8 = null, yes: bool = false },
    enable: []const u8,
    disable: []const u8,
    remove: []const u8,
};

pub const Parsed = union(enum) {
    command: Command,
    usage: struct { verb: ?Verb, message: []const u8 },
};

const PromptVerb = enum { add, update };

const PromptOps = struct {
    ctx: ?*anyopaque = null,
    is_tty: *const fn (?*anyopaque) error{TerminalHungUp}!bool = defaultIsTty,
    confirm: *const fn (?*anyopaque, *Writer, PromptVerb, []const u8, *decision_line.OneShot) anyerror!bool = defaultConfirm,
};

/// Asks whether the terminal that stdout or stderr writes to hung up: a write that
/// found a hang-up, or a check that sees one now. Only the CLI sets it, so a mod
/// change ends before it runs (`tests/tla/cli_hangup/CliHangupEffects.tla` `NoEffectAfterGone`).
pub const HangUpProbe = struct {
    ctx: *const anyopaque,
    check: *const fn (*const anyopaque) bool,
};

pub const Context = struct {
    /// Optional terminal version banner emitted before human CLI text output.
    banner: []const u8 = "",
    gpa: Allocator,
    out: *Writer,
    err: *Writer,
    surface: Surface,
    home: []const u8,
    cancel: ?*const std.atomic.Value(bool) = null,
    prompt: PromptOps = .{},
    changed: ?*bool = null,
    stdio_hung_up: ?HangUpProbe = null,

    fn markChanged(self: Context) void {
        if (self.changed) |flag| flag.* = true;
    }

    /// Whether the terminal that stdout or stderr writes to hung up.
    fn stdioHungUp(self: Context) bool {
        const probe = self.stdio_hung_up orelse return false;
        return probe.check(probe.ctx);
    }
};

/// Ends a mod change before it runs when the terminal that stdout or stderr writes to hung up. Each
/// change calls it right before it runs (`tests/tla/cli_hangup/CliHangupEffects.tla` `NoEffectAfterGone`).
fn failIfStdioHungUp(c: Context) error{TerminalHungUp}!void {
    if (c.stdioHungUp()) return error.TerminalHungUp;
}

/// Whether stdin `fd` is a terminal to answer on. A terminal that hung up is
/// `TerminalHungUp`, checked first, because macOS still calls its pty a terminal
/// (`terminal_hangup.terminalHungUp`).
fn stdinTtyOrHungUp(fd: std.posix.fd_t) error{TerminalHungUp}!bool {
    if (terminal_hangup.terminalHungUp(fd)) return error.TerminalHungUp;
    return (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).isTty(io_mod.getIo()) catch false;
}

fn defaultIsTty(_: ?*anyopaque) error{TerminalHungUp}!bool {
    return stdinTtyOrHungUp(std.posix.STDIN_FILENO);
}

fn defaultConfirm(_: ?*anyopaque, err_writer: *Writer, verb: PromptVerb, mod_name: []const u8, decision: *decision_line.OneShot) anyerror!bool {
    const label = switch (verb) {
        .add => "Install ",
        .update => "Update ",
    };
    // Only a "y" typed after the question shows, outside every paste,
    // installs (`decision_line.zig`).
    decision.begin();
    defer decision.end();
    try err_writer.print("\n{s}{f}? [y/N] ", .{ label, text_utils.terminalSafe(mod_name) });
    if (decision.notice()) |line| try err_writer.print("\n{s}", .{line});
    try err_writer.flush();

    return readConfirmAnswer(decision, std.Io.File.stdin());
}

fn readConfirmAnswer(decision: *decision_line.OneShot, file: std.Io.File) anyerror!bool {
    return decision.readYes(file, &.{"y"});
}

fn confirmFromPipeText(text: []const u8) anyerror!bool {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(io_mod.getIo());
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(io_mod.getIo(), text);
    writer_end.close(io_mod.getIo());
    var decision: decision_line.OneShot = .{};
    return readConfirmAnswer(&decision, reader_end);
}

test "a [y/N] answer from a pipe: y confirms, any other line declines, and end of input declines" {
    try std.testing.expect(try confirmFromPipeText("y\n"));
    try std.testing.expect(try confirmFromPipeText("Y\r\n"));
    try std.testing.expect(!try confirmFromPipeText("no\n"));
    try std.testing.expect(!try confirmFromPipeText(""));
}

test "a [y/N] read from a revoked terminal is a hang-up, not a decline" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    var decision: decision_line.OneShot = .{};
    try std.testing.expectError(error.TerminalHungUp, readConfirmAnswer(&decision, slave));
}

test "a terminal that hung up before the install question ends the verb with 129 and asks nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.createDirPath(io_mod.getIo(), "src");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"plain\",\"version\":\"1.0.0\",\"description\":\"Plain\"}",
    });
    const src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{ .hung_up = true };

    try std.testing.expectEqual(output_contracts.terminal_hung_up_exit_code, try runTestVerbs(alloc, .cli, home, &.{ "add", src }, &prompt, &out, &err));
    try std.testing.expect(!prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "Cannot confirm") == null);
    try std.testing.expect(std.mem.find(u8, err.items, "[y/N]") == null);
}

test "stdin is a terminal while its pty is open, and a hang-up once the pty's master closed" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    try std.testing.expect(try stdinTtyOrHungUp(pty.slave));
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.TerminalHungUp, stdinTtyOrHungUp(pty.slave));

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(io_mod.getIo());
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer writer_end.close(io_mod.getIo());
    try std.testing.expect(!try stdinTtyOrHungUp(pipe[0]));

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());
    try std.testing.expect(!try stdinTtyOrHungUp(null_file.handle));
}

fn hungUpAlways(_: *const anyopaque) bool {
    return true;
}

test "add --yes ends with 129 and installs nothing when stderr reports its terminal hung up" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.createDirPath(io_mod.getIo(), "src");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"plain\",\"version\":\"1.0.0\",\"description\":\"Plain\"}",
    });
    const src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src);

    var out_w: Writer.Allocating = .init(alloc);
    defer out_w.deinit();
    var err_w: Writer.Allocating = .init(alloc);
    defer err_w.deinit();
    const probe_ctx: u8 = 0;
    const code = run(.{
        .gpa = alloc,
        .out = &out_w.writer,
        .err = &err_w.writer,
        .surface = .cli,
        .home = home,
        .stdio_hung_up = .{ .ctx = &probe_ctx, .check = hungUpAlways },
    }, &.{ "add", "--yes", src });

    try std.testing.expectEqual(output_contracts.terminal_hung_up_exit_code, code);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "Installed") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "home/.fx/mods/plain", .{}));
}

/// The bytes of both streams, in the order they reach one terminal.
const OrderedSink = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *OrderedSink) void {
        self.bytes.deinit(self.gpa);
    }
};

/// A stream with its own buffer, which hands its bytes to the sink only when it flushes, as a terminal's does.
const OrderedStream = struct {
    sink: *OrderedSink,
    writer: Writer,

    fn init(sink: *OrderedSink, buffer: []u8) OrderedStream {
        return .{ .sink = sink, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *OrderedStream = @alignCast(@fieldParentPtr("writer", w));
        const buffered = w.buffered();
        w.end = 0;
        try self.emit(buffered);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.emit(last);
        return n + last.len * splat;
    }

    fn emit(self: *OrderedStream, bytes: []const u8) Writer.Error!void {
        self.sink.bytes.appendSlice(self.sink.gpa, bytes) catch return error.WriteFailed;
    }
};

test "a batch update writes a mod's stderr line before the next mod's result line on one terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.createDirPath(io_mod.getIo(), "alpha");
    try tmp.dir.createDirPath(io_mod.getIo(), "beta");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "alpha/mod.json", .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"description\":\"Alpha\"}" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "beta/mod.json", .data = "{\"name\":\"beta\",\"version\":\"1.0.0\",\"description\":\"Beta\"}" });
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "alpha");
    defer alloc.free(alpha_src);
    const beta_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "beta");
    defer alloc.free(beta_src);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{};
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "add", "--yes", alpha_src }, &prompt, &out, &err));
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "add", "--yes", beta_src }, &prompt, &out, &err));

    // alpha adds a provider, so its update needs a confirmation that a batch without a terminal refuses: that line goes to stderr.
    // beta changes only its version, so its result line goes to stdout after alpha's stderr line.
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.1.0\",\"description\":\"Alpha\",\"providers\":{\"alpha\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"}}}}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "beta/mod.json", .data = "{\"name\":\"beta\",\"version\":\"2.0.0\",\"description\":\"Beta\"}" });

    var sink: OrderedSink = .{ .gpa = alloc };
    defer sink.deinit();
    var out_buf: [1024]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_stream = OrderedStream.init(&sink, &out_buf);
    var err_stream = OrderedStream.init(&sink, &err_buf);
    var batch_prompt: TestPrompt = .{};
    const code = run(.{
        .gpa = alloc,
        .out = &out_stream.writer,
        .err = &err_stream.writer,
        .surface = .cli,
        .home = home,
        .prompt = batch_prompt.ops(),
    }, &.{"update"});

    try std.testing.expectEqual(@as(u8, 1), code);
    const alpha_line = std.mem.find(u8, sink.bytes.items, "alpha: update adds") orelse return error.TestUnexpectedResult;
    const beta_line = std.mem.find(u8, sink.bytes.items, "beta: updated") orelse return error.TestUnexpectedResult;
    try std.testing.expect(alpha_line < beta_line);
}

test "every way out of fx mod add and update ends the span it began, so its settle runs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "plain");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "plain/mod.json", .data = "{\"name\":\"plain\",\"version\":\"1.0.0\",\"description\":\"Plain\"}" });
    try tmp.dir.createDirPath(io_mod.getIo(), "empty");
    try tmp.dir.createDirPath(io_mod.getIo(), "bad");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "bad/mod.json", .data = "{" });
    const plain = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "plain");
    defer alloc.free(plain);
    const empty = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "empty");
    defer alloc.free(empty);
    const bad = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "bad");
    defer alloc.free(bad);
    const missing = try alloc.print("{s}/missing", .{home});
    defer alloc.free(missing);

    const Case = struct { args: []const []const u8, prompt: TestPrompt, spans: usize };
    const cases = [_]Case{
        // Each preparation failure.
        .{ .args = &.{ "add", missing }, .prompt = .{}, .spans = 1 },
        .{ .args = &.{ "add", empty }, .prompt = .{}, .spans = 1 },
        .{ .args = &.{ "add", bad }, .prompt = .{}, .spans = 1 },
        // No terminal, a hang-up, a no, and a yes.
        .{ .args = &.{ "add", plain }, .prompt = .{ .tty = false }, .spans = 1 },
        .{ .args = &.{ "add", plain }, .prompt = .{ .hung_up = true }, .spans = 1 },
        .{ .args = &.{ "add", plain }, .prompt = .{ .tty = true, .answer = false }, .spans = 1 },
        .{ .args = &.{ "add", plain }, .prompt = .{ .tty = true, .answer = true }, .spans = 1 },
        // `--yes` asks nothing and begins no span.
        .{ .args = &.{ "add", "--yes", plain }, .prompt = .{}, .spans = 0 },
        .{ .args = &.{ "update", "no-such-mod" }, .prompt = .{}, .spans = 1 },
        .{ .args = &.{ "update", "Not A Name" }, .prompt = .{}, .spans = 1 },
        .{ .args = &.{"update"}, .prompt = .{ .tty = true }, .spans = 1 },
    };
    for (cases) |case| {
        var prompt = case.prompt;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var err: std.ArrayList(u8) = .empty;
        defer err.deinit(alloc);
        const open_before = decision_line.test_open_spans;
        const begun_before = decision_line.test_spans_begun;
        _ = try runTestVerbs(alloc, .cli, home, case.args, &prompt, &out, &err);
        try std.testing.expectEqual(open_before, decision_line.test_open_spans);
        try std.testing.expectEqual(begun_before + case.spans, decision_line.test_spans_begun);
    }
}

/// A probe whose answer the test changes between two commands, as a terminal hangs up between them.
const HangUpFlag = struct {
    hung_up: bool = false,

    fn check(ctx: *const anyopaque) bool {
        const self: *const HangUpFlag = @ptrCast(@alignCast(ctx));
        return self.hung_up;
    }
};

fn runWithHangUpFlag(alloc: Allocator, home: []const u8, args: []const []const u8, flag: *const HangUpFlag) !u8 {
    var out_w: Writer.Allocating = .init(alloc);
    defer out_w.deinit();
    var err_w: Writer.Allocating = .init(alloc);
    defer err_w.deinit();
    return run(.{
        .gpa = alloc,
        .out = &out_w.writer,
        .err = &err_w.writer,
        .surface = .cli,
        .home = home,
        .stdio_hung_up = .{ .ctx = flag, .check = HangUpFlag.check },
    }, args);
}

/// The `fx mod list --json` output for `home`, owned by the caller.
fn listedJson(alloc: Allocator, home: []const u8) ![]u8 {
    var out_w: Writer.Allocating = .init(alloc);
    defer out_w.deinit();
    var err_w: Writer.Allocating = .init(alloc);
    defer err_w.deinit();
    _ = run(.{ .gpa = alloc, .out = &out_w.writer, .err = &err_w.writer, .surface = .cli, .home = home }, &.{ "list", "--json" });
    return alloc.dupe(u8, out_w.written());
}

test "rm, off, on, and a plain update change nothing once the terminal hung up, and change once it has not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "src");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "src/mod.json", .data = "{\"name\":\"plain\",\"version\":\"1.0.0\",\"description\":\"Plain\"}" });
    const src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src);

    var flag: HangUpFlag = .{};
    try std.testing.expectEqual(@as(u8, 0), try runWithHangUpFlag(alloc, home, &.{ "add", "--yes", src }, &flag));
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "src/mod.json", .data = "{\"name\":\"plain\",\"version\":\"2.0.0\",\"description\":\"Plain\"}" });

    flag.hung_up = true;
    try std.testing.expectEqual(@as(u8, 129), try runWithHangUpFlag(alloc, home, &.{ "update", "plain" }, &flag));
    var listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"version\":\"1.0.0\"") != null);
    alloc.free(listed);

    try std.testing.expectEqual(@as(u8, 129), try runWithHangUpFlag(alloc, home, &.{ "off", "plain" }, &flag));
    listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"status\":\"on\"") != null);
    alloc.free(listed);

    flag.hung_up = false;
    try std.testing.expectEqual(@as(u8, 0), try runWithHangUpFlag(alloc, home, &.{ "off", "plain" }, &flag));
    flag.hung_up = true;
    try std.testing.expectEqual(@as(u8, 129), try runWithHangUpFlag(alloc, home, &.{ "on", "plain" }, &flag));
    listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"status\":\"off\"") != null);
    alloc.free(listed);

    try std.testing.expectEqual(@as(u8, 129), try runWithHangUpFlag(alloc, home, &.{ "rm", "plain" }, &flag));
    listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"name\":\"plain\"") != null);
    alloc.free(listed);

    flag.hung_up = false;
    try std.testing.expectEqual(@as(u8, 0), try runWithHangUpFlag(alloc, home, &.{ "on", "plain" }, &flag));
    try std.testing.expectEqual(@as(u8, 0), try runWithHangUpFlag(alloc, home, &.{ "update", "plain" }, &flag));
    listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"version\":\"2.0.0\"") != null);
    alloc.free(listed);

    try std.testing.expectEqual(@as(u8, 0), try runWithHangUpFlag(alloc, home, &.{ "rm", "plain" }, &flag));
    listed = try listedJson(alloc, home);
    try std.testing.expect(std.mem.find(u8, listed, "\"name\":\"plain\"") == null);
    alloc.free(listed);
}

fn parseVerbToken(token: []const u8) ?Verb {
    if (std.mem.eql(u8, token, "ls")) return .list;
    if (std.mem.eql(u8, token, "rm")) return .remove;
    if (std.mem.eql(u8, token, "on")) return .enable;
    if (std.mem.eql(u8, token, "off")) return .disable;
    return std.meta.stringToEnum(Verb, token);
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help");
}

const Flag = enum { yes, json };
const VerbFlags = struct { docs: command_specs.PackedOptionList, ids: []const Flag };

fn verbFlagsFor(comptime docs: command_specs.PackedOptionList) VerbFlags {
    const ids = comptime ids: {
        var ids: [docs.items.len]Flag = undefined;
        for (0..docs.items.len) |i| {
            const name = cli_flags.flagName(docs.flag(i))[2..];
            var field: [name.len]u8 = undefined;
            for (name, &field) |c, *f| f.* = if (c == '-') '_' else c;
            const final = field;
            ids[i] = @field(Flag, &final);
        }
        break :ids ids;
    };
    return .{ .docs = docs, .ids = &ids };
}

fn verbFlags(verb: Verb, surface: Surface) VerbFlags {
    return switch (verb) {
        .add, .update => verbFlagsFor(builtin_commands.mod_add_options),
        .list => if (surface == .cli) verbFlagsFor(builtin_commands.mod_list_options) else verbFlagsFor(.empty),
        .show => if (surface == .cli) verbFlagsFor(builtin_commands.mod_show_options) else verbFlagsFor(.empty),
        .enable, .disable, .remove => verbFlagsFor(.empty),
    };
}

pub noinline fn parse(arena: Allocator, surface: Surface, args: []const []const u8) Allocator.Error!Parsed {
    const p = surface.prog();
    if (args.len == 0) return .{ .command = .{ .list = .{ .json = false } } };
    if (isHelp(args[0]) or std.mem.eql(u8, args[0], "help")) return .{ .command = .{ .help = null } };

    const verb = parseVerbToken(args[0]) orelse {
        const old = args[0];
        const command = surface.progWithArticle();
        if (settings_messages.closest(old, &verb_names)) |near| {
            return usage(arena, null, "'{f}' isn't {s} command; did you mean {s}?", .{ text_utils.terminalSafe(old), command, near });
        }
        return usage(arena, null, "'{f}' isn't {s} command.", .{ text_utils.terminalSafe(old), command });
    };

    const rest = args[1..];
    for (rest) |a| if (isHelp(a)) return .{ .command = .{ .help = verb } };

    const words = try arena.alloc([:0]const u8, rest.len);
    for (rest, words) |a, *word| word.* = try arena.dupeSentinel(u8, a, 0);
    const flags = verbFlags(verb, surface);
    var parser: cli_flags.Parser = .init(flags.docs, words);
    var positionals: std.ArrayList([]const u8) = .empty;
    var json = false;
    var yes = false;

    while (true) {
        const item = parser.next() catch {
            var text: Writer.Allocating = .init(arena);
            parser.failure.?.write(&text.writer) catch return error.OutOfMemory;
            return usage(arena, verb, "{s} {s}: {s}", .{ p, @tagName(verb), text.written() });
        } orelse break;
        const match = switch (item) {
            .positional => |word| {
                try positionals.append(arena, word);
                continue;
            },
            .option => |match| match,
        };
        switch (flags.ids[match.index]) {
            .json => json = true,
            .yes => yes = true,
        }
    }

    const pos = positionals.items;
    return switch (verb) {
        .list => {
            if (pos.len > 0) return usage(arena, verb, "{s} list takes no arguments.", .{p});
            return .{ .command = .{ .list = .{ .json = json } } };
        },
        .show => {
            if (pos.len != 1) return usage(arena, verb, "{s} show needs one mod NAME.", .{p});
            return .{ .command = .{ .show = .{ .name = pos[0], .json = json } } };
        },
        .add => {
            if (pos.len != 1) return usage(arena, verb, "{s} add needs one folder or git URL.", .{p});
            return .{ .command = .{ .add = .{ .source = pos[0], .yes = yes } } };
        },
        .update => {
            if (pos.len > 1) return usage(arena, verb, "{s} update takes at most one mod NAME.", .{p});
            return .{ .command = .{ .update = .{ .name = if (pos.len == 1) pos[0] else null, .yes = yes } } };
        },
        .enable, .disable, .remove => {
            if (pos.len != 1) return usage(arena, verb, "{s} {s} needs one mod NAME.", .{ p, @tagName(verb) });
            return .{ .command = switch (verb) {
                .enable => .{ .enable = pos[0] },
                .disable => .{ .disable = pos[0] },
                .remove => .{ .remove = pos[0] },
                else => unreachable,
            } };
        },
    };
}

fn usage(arena: Allocator, verb: ?Verb, comptime fmt: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .usage = .{ .verb = verb, .message = try arena.print(fmt, args) } };
}

pub noinline fn writeUsage(w: *Writer, surface: Surface, verb: ?Verb) Writer.Error!void {
    const p = surface.prog();
    const json = if (surface == .cli) " [--json]" else "";
    const v = verb orelse {
        try w.print(
            \\usage: {s} <command> ...
            \\
            \\  list{s:<24}list installed mods
            \\  show NAME{s:<19}show details for an installed mod
            \\  add SOURCE [--yes]          install from a folder or git URL[@ref]
            \\  update [NAME] [--yes]       update one mod, or every installed mod
            \\  enable NAME                 enable an installed mod (alias: on)
            \\  disable NAME                disable an installed mod (alias: off)
            \\  remove NAME                 remove an installed mod
            \\
        , .{ p, json, json });
        return;
    };
    try w.writeAll("usage: ");
    try w.writeAll(p);
    try w.writeByte(' ');
    switch (v) {
        .list => {
            try w.writeAll("list");
            try w.writeAll(json);
        },
        .show => {
            try w.writeAll("show NAME");
            try w.writeAll(json);
        },
        .add => try w.writeAll("add [--yes] <folder|git URL[@ref]>"),
        .update => try w.writeAll("update [--yes] [NAME]"),
        .enable => try w.writeAll("enable NAME"),
        .disable => try w.writeAll("disable NAME"),
        .remove => try w.writeAll("remove NAME"),
    }
    try w.writeByte('\n');
}

pub fn run(c: Context, args: []const []const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = runParsed(c, arena, args) catch |err| code: {
        debug_trace.logf("mods", "mod verb failed err={s}", .{@errorName(err)});
        // A revoked terminal ends the verb quietly, as the other CLI commands do.
        if (err == error.TerminalHungUp) break :code output_contracts.terminal_hung_up_exit_code;
        // With stderr closed there is nowhere left to say it; the exit code still does.
        c.err.print("{s}: {s}\n", .{ c.surface.prog(), describeError(err) }) catch {};
        break :code 1;
    };
    // A closed stdout loses only text; the exit code still says how the verb ended.
    c.out.flush() catch {};
    // The same holds for a closed stderr.
    c.err.flush() catch {};
    return code;
}

fn jsonUsageKind(surface: Surface, verb: ?Verb, args: []const []const u8) ?[]const u8 {
    if (surface != .cli or args.len == 0) return null;
    const kind: []const u8 = switch (verb orelse return null) {
        .list => "mod_list",
        .show => "mod_show",
        else => return null,
    };
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) return kind;
    }
    return null;
}

fn writeJsonUsage(arena: Allocator, w: *Writer, kind: []const u8, prefix: []const u8, message: []const u8) !void {
    const text = if (std.mem.startsWith(u8, message, prefix)) message[prefix.len..] else message;
    const rendered = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = text,
        .code = "InvalidLocalSurfaceArgs",
    }).renderJson(arena);
    try w.writeAll(rendered);
    try w.writeByte('\n');
}

fn runParsed(c: Context, arena: Allocator, args: []const []const u8) !u8 {
    const command = switch (try parse(arena, c.surface, args)) {
        .command => |cmd| cmd,
        .usage => |u| {
            if (jsonUsageKind(c.surface, u.verb, args)) |kind| {
                const prefix = try arena.print("{s} {s}: ", .{ c.surface.prog(), args[0] });
                try writeJsonUsage(arena, c.out, kind, prefix, u.message);
                return 2;
            }
            try c.err.print("{s}\n", .{u.message});
            try writeUsage(c.err, c.surface, u.verb);
            return 2;
        },
    };
    switch (command) {
        .help => |verb| {
            if (c.banner.len > 0) try c.out.writeAll(c.banner);
            try writeUsage(c.out, c.surface, verb);
            return 0;
        },
        else => if (!std.Io.Dir.path.isAbsolute(c.home)) return error.HomeNotSet,
    }
    const root = try profile_paths.modsDir(arena, c.home);
    const show_banner = switch (command) {
        .help => false,
        .list => |l| !l.json,
        .show => |s| !s.json,
        else => true,
    };
    if (show_banner and c.banner.len > 0) {
        try failIfStdioHungUp(c);
        try c.out.writeAll(c.banner);
        try c.out.flush();
    }
    return switch (command) {
        .help => unreachable,
        .list => |l| runList(c, arena, root, l.json),
        .show => |s| runShow(c, arena, root, s.name, s.json),
        .add => |a| runAdd(c, arena, root, a.source, a.yes),
        .update => |u| runUpdate(c, arena, root, u.name, u.yes),
        .enable => |name| runSetOn(c, root, name, true),
        .disable => |name| runSetOn(c, root, name, false),
        .remove => |name| runRemove(c, root, name),
    };
}

noinline fn runList(c: Context, arena: Allocator, root: []const u8, json: bool) !u8 {
    var listing = try mods.list(arena, root);
    defer listing.deinit(arena);

    const entries = try arena.alloc(output_contracts.ModEntrySnapshot, listing.mods.len);
    for (listing.mods, entries) |item, *entry| {
        const record = readOptionalSourceRecord(arena, root, item.name);
        const status: []const u8 = if (item.problem != null) "broken" else if (item.on) "on" else "off";
        entry.* = .{
            .name = item.name,
            .version = item.version,
            .status = status,
            .on = item.on,
            .source = if (record) |r| r.source else null,
            .ref = if (record) |r| r.ref else null,
            .commit = if (record) |r| r.commit else null,
            .pinned = if (record) |r| r.pinned else false,
            .path = item.path,
            .err = if (item.problem) |p| modProblemText(p) else null,
        };
    }

    const snapshot: output_contracts.ModListSnapshot = .{
        .mods = entries,
        .over_limit = listing.over_limit,
        .empty_hint = c.surface.prog(),
    };
    const rendered = try snapshot.render(arena, if (json) .json else .text);
    try c.out.writeAll(rendered);
    if (json) try c.out.writeByte('\n');
    return 0;
}

noinline fn runShow(c: Context, arena: Allocator, root: []const u8, name: []const u8, json: bool) !u8 {
    if (!mods.manifest.validName(name)) {
        return writeShowMissing(c, arena, name, json, "Mod name must use lowercase letters, digits, and hyphens only.");
    }

    var loaded = try mods.load(arena, root, name);
    defer loaded.deinit(arena);

    const record = readOptionalSourceRecord(arena, root, name);

    switch (loaded) {
        .none => return writeShowMissing(c, arena, name, json, null),
        .bad => |bad| return writeShowBroken(c, arena, name, bad.on, record, modProblemText(bad.problem), json),
        .mod => |m| {
            var pinned_opt: ?mods.Pin = null;
            defer if (pinned_opt) |*p| p.release(arena, io_mod.getIo());
            const details_dir = if (m.on) blk: {
                switch (try mods.pin(arena, root, name)) {
                    .pinned => |p| {
                        pinned_opt = p;
                        break :blk p.path;
                    },
                    .not_installed => return writeShowMissing(c, arena, name, json, null),
                    .bad_link => return writeShowBroken(c, arena, name, m.on, record, modProblemText(.dangling), json),
                    .busy => {
                        const msg = try arena.print("another fx is changing mod '{f}'; try again.", .{text_utils.terminalSafe(name)});
                        if (json) {
                            const rendered = try (output_contracts.CommandFailureSnapshot{
                                .kind = "mod_show",
                                .message = msg,
                                .code = "ModBusy",
                            }).renderJson(arena);
                            try c.out.writeAll(rendered);
                            try c.out.writeByte('\n');
                        } else {
                            try writeErrLine(c, "show", msg);
                        }
                        return 1;
                    },
                }
            } else m.path;

            const detail = readModDetails(arena, root, name, details_dir);
            const snapshot: output_contracts.ModShowSnapshot = .{
                .name = name,
                .version = m.version,
                .status = if (m.on) "on" else "off",
                .on = m.on,
                .description = detail.description,
                .source = if (record) |r| r.source else null,
                .ref = if (record) |r| r.ref else null,
                .commit = if (record) |r| r.commit else null,
                .pinned = if (record) |r| r.pinned else false,
                .path = m.path,
                .err = detail.err,
                .providers = detail.providers,
                .assets = detail.assets,
            };
            const rendered = try snapshot.render(arena, if (json) .json else .text);
            try c.out.writeAll(rendered);
            if (json) try c.out.writeByte('\n');
            return 0;
        },
    }
}

noinline fn writeShowBroken(
    c: Context,
    arena: Allocator,
    name: []const u8,
    on: bool,
    record: ?mods.source.Record,
    err_msg: []const u8,
    json: bool,
) !u8 {
    const snapshot: output_contracts.ModShowSnapshot = .{
        .name = name,
        .status = "broken",
        .on = on,
        .source = if (record) |r| r.source else null,
        .ref = if (record) |r| r.ref else null,
        .commit = if (record) |r| r.commit else null,
        .pinned = if (record) |r| r.pinned else false,
        .err = err_msg,
    };
    const rendered = try snapshot.render(arena, if (json) .json else .text);
    try c.out.writeAll(rendered);
    if (json) try c.out.writeByte('\n');
    return 1;
}

noinline fn writeShowMissing(c: Context, arena: Allocator, name: []const u8, json: bool, custom_msg: ?[]const u8) !u8 {
    const msg = custom_msg orelse try arena.print("No mod named {f}. Run {s} list to see installed mods.", .{ text_utils.terminalSafe(name), c.surface.prog() });
    if (json) {
        const rendered = try (output_contracts.CommandFailureSnapshot{
            .kind = "mod_show",
            .message = msg,
            .code = "ModNotFound",
        }).renderJson(arena);
        try c.out.writeAll(rendered);
        try c.out.writeByte('\n');
    } else {
        try writeErrLine(c, null, msg);
    }
    return 1;
}

noinline fn runAdd(c: Context, arena: Allocator, root: []const u8, arg: []const u8, yes: bool) !u8 {
    var decision: decision_line.OneShot = .{};
    beginQuestionSpan(c, yes, &decision);
    defer decision.endSpan();
    var prep = switch (try mods.prepareInstall(arena, root, arg, c.cancel)) {
        .prepared => |p| p,
        .not_a_folder => |path| {
            try writeErrSafeLine(c, "add", "", path, " is not a folder.");
            return 1;
        },
        .source_invalid => |problem| {
            try writeErrLine(c, "add", sourceProblemText(problem));
            return 1;
        },
        .fetch_failed => |failed| {
            try writeFetchFailure(c, "add", arg, failed);
            return 1;
        },
        .no_manifest => {
            try writeErrLine(c, "add", "mod.json is missing.");
            return 1;
        },
        .not_regular_manifest => {
            try writeErrLine(c, "add", "mod.json must be a regular file, not a link or special file.");
            return 1;
        },
        .bad_manifest => |err| {
            try writeErrLine(c, "add", mods.manifest.message(err));
            return 1;
        },
        .bad_providers => |bad| {
            try writeBadProviders(c, "add", bad.path, bad.err);
            return 1;
        },
        .bad_mcp => |bad| {
            try writeBadMcp(c, "add", bad.server, bad.reason);
            return 1;
        },
    };
    defer prep.discard(arena);

    const preview = try buildInstallPreview(arena, &prep);
    const preview_text = try preview.renderText(arena);

    if (yes) {
        // `--yes` installs a new fetch, which can differ from an earlier
        // preview when a branch moved, so the screen shows what goes in.
        if (c.surface == .shell) {
            try c.out.writeAll(preview_text);
        } else {
            // A hung-up terminal on stdout or stderr ends the install before its preview is written, so nothing shows
            // and nothing installs (`tests/e2e/mods.test.ts` "fx mod on a terminal that hung up before the command").
            // Then a closed stderr loses only the preview, and the install still runs. The check before the install
            // covers a hang-up during the preview.
            try failIfStdioHungUp(c);
            c.err.writeAll(preview_text) catch {};
            // Flush now, so a terminal shows the preview before the buffered result line.
            c.err.flush() catch {};
        }
    } else {
        if (c.surface == .shell) {
            try c.out.writeAll(preview_text);
            try c.out.print("\nRun /mods add {f} --yes to install.\n", .{text_utils.terminalSafe(arg)});
            return 0;
        }
        if (!(try c.prompt.is_tty(c.prompt.ctx))) {
            try c.err.writeAll(preview_text);
            try c.err.writeAll("\nCannot confirm installation without a terminal. Re-run with --yes to install.\n");
            return 1;
        }
        try c.err.writeAll(preview_text);
        const confirmed = try c.prompt.confirm(c.prompt.ctx, c.err, .add, prep.manifest.name, &decision);
        if (!confirmed) {
            try c.err.writeAll("Cancelled.\n");
            return 1;
        }
    }

    try failIfStdioHungUp(c);
    switch (try mods.commitInstall(arena, root, &prep)) {
        .installed => |inst| {
            c.markChanged();
            try c.out.print("Installed {f} ({f}).", .{
                text_utils.terminalSafe(inst.name),
                text_utils.terminalSafe(inst.version),
            });
            try writeOutRestartEnd(c);
            return 0;
        },
        .refused => |outcome| {
            try writeOutcomeFailure(c, "add", prep.manifest.name, outcome);
            return 1;
        },
        else => unreachable,
    }
}

noinline fn writeBadProviders(c: Context, verb_name: []const u8, path: []const u8, err: anyerror) !void {
    const advice = configured_provider.mod_failure_advice(err) orelse "could not parse providers";
    try writeErrPrefix(c, verb_name);
    if (path.len > 0) {
        try c.err.print("providers.{f}: {s}.\n", .{ text_utils.terminalSafe(path), advice });
    } else {
        try c.err.print("providers: {s}.\n", .{advice});
    }
}

noinline fn writeBadMcp(c: Context, verb_name: []const u8, server: []const u8, reason: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    if (server.len > 0) {
        try c.err.print("mcp.{f}: {s}.\n", .{ text_utils.terminalSafe(server), reason });
    } else {
        try c.err.print("mcp: {s}.\n", .{reason});
    }
}

noinline fn runUpdate(c: Context, arena: Allocator, root: []const u8, maybe_name: ?[]const u8, yes: bool) !u8 {
    var decision: decision_line.OneShot = .{};
    beginQuestionSpan(c, yes, &decision);
    defer decision.endSpan();
    if (maybe_name) |name| {
        if (!mods.manifest.validName(name)) {
            try writeErrSafeLine(c, "update", "invalid mod name '", name, "'.");
            return 1;
        }
        return switch (try runSingleUpdate(c, arena, root, name, yes, false, &decision)) {
            .ok, .changed => 0,
            .shell_pending => 0,
            .failed => 1,
        };
    }

    var listing = try mods.list(arena, root);
    defer listing.deinit(arena);
    if (listing.mods.len == 0) {
        try c.out.writeAll("No mods installed.\n");
        return 0;
    }

    var any_failed = false;
    var any_changed = false;
    for (listing.mods) |item| {
        // Checked before each mod is prepared, so a hang-up after one mod's result line stops the batch before the
        // next mod fetches or changes anything (`tests/tla/cli_hangup/CliHangupEffects.tla` `NoEffectAfterGone`).
        try failIfStdioHungUp(c);
        const outcome = try runSingleUpdate(c, arena, root, item.name, yes, true, &decision);
        // A mod's stderr lines (a refusal, a cancel, a failure) go out before the next mod's result line, so a shared terminal shows them in order.
        // A closed stderr loses only those lines, and a hang-up is caught by the next check.
        c.err.flush() catch {};
        switch (outcome) {
            .ok, .shell_pending => {},
            .changed => any_changed = true,
            .failed => any_failed = true,
        }
    }
    if (any_changed) {
        c.markChanged();
        try writeRestartLine(c);
    }
    return if (any_failed) 1 else 0;
}

/// A command that may ask on the terminal turns paste mode on before it
/// fetches, so a paste while it fetches has markers and never answers the
/// question. `--yes` and fx's shell ask nothing.
fn beginQuestionSpan(c: Context, yes: bool, decision: *decision_line.OneShot) void {
    if (yes or c.surface == .shell) return;
    decision.beginSpan();
}

const SingleUpdateOutcome = enum { ok, changed, shell_pending, failed };

noinline fn runSingleUpdate(
    c: Context,
    arena: Allocator,
    root: []const u8,
    name: []const u8,
    yes: bool,
    batch: bool,
    decision: *decision_line.OneShot,
) !SingleUpdateOutcome {
    const prep_res = try mods.prepareUpdate(arena, root, name, c.cancel);
    switch (prep_res) {
        .prepared => |prep_const| {
            var prep = prep_const;
            defer prep.discard(arena);

            const old_views = try providerViews(arena, prep.old_providers);
            const new_views = try providerViews(arena, prep.install.providers);
            const diff = diffUpdateSafety(old_views, new_views, prep.old_mcp.items, prep.new_mcp.items, prep.files_changed);

            if (diff.needsConfirm()) {
                const preview = try buildInstallPreview(arena, &prep.install);
                const preview_text = try preview.renderText(arena);
                if (yes) {
                    if (c.surface == .shell) {
                        try writeUpdatePreview(c.out, preview_text, diff);
                    } else {
                        // A hung-up terminal on stdout or stderr ends the update before its preview is written, so nothing
                        // shows and nothing changes (`tests/e2e/mods.test.ts` "fx mod on a terminal that hung up before the
                        // command"). Then a closed stderr loses only the preview, and the update still runs. The check before
                        // the update covers a hang-up during the preview.
                        try failIfStdioHungUp(c);
                        writeUpdatePreview(c.err, preview_text, diff) catch {};
                        // Flush now, so a terminal shows the preview before the buffered result line.
                        c.err.flush() catch {};
                    }
                } else if (c.surface == .shell) {
                    try writeUpdatePreview(c.out, preview_text, diff);
                    try c.out.print("\nRun /mods update {f} --yes to update.\n", .{text_utils.terminalSafe(name)});
                    return .shell_pending;
                } else if (!(try c.prompt.is_tty(c.prompt.ctx))) {
                    if (batch) {
                        try c.err.print(
                            "{f}: update adds or changes what the mod runs or sends; run fx mod update {f} --yes\n",
                            .{ text_utils.terminalSafe(name), text_utils.terminalSafe(name) },
                        );
                    } else {
                        try writeUpdatePreview(c.err, preview_text, diff);
                        try c.err.writeAll("\nCannot confirm update without a terminal. Re-run with --yes to update.\n");
                    }
                    return .failed;
                } else {
                    try writeUpdatePreview(c.err, preview_text, diff);
                    const confirmed = try c.prompt.confirm(c.prompt.ctx, c.err, .update, name, decision);
                    if (!confirmed) {
                        if (batch) {
                            try c.err.print("{f}: cancelled\n", .{text_utils.terminalSafe(name)});
                        } else {
                            try c.err.writeAll("Cancelled.\n");
                        }
                        return .failed;
                    }
                }
            }

            try failIfStdioHungUp(c);
            const res = try mods.commitUpdate(arena, root, &prep);
            const ok = try writeRefreshResult(c, name, res, batch);
            if (!ok) return .failed;
            if (res == .updated or res == .folder_copied) {
                if (!batch) c.markChanged();
                return .changed;
            }
            return .ok;
        },
        .up_to_date => |commit| {
            _ = try writeRefreshResult(c, name, .{ .up_to_date = commit }, batch);
            return .ok;
        },
        .pinned => |ref| {
            _ = try writeRefreshResult(c, name, .{ .pinned = ref }, batch);
            return .ok;
        },
        .not_installed => {
            try writeRefreshFailure(c, name, .not_installed);
            return .failed;
        },
        .bad_mod => {
            try writeRefreshFailure(c, name, .bad_mod);
            return .failed;
        },
        .no_record => {
            try writeRefreshFailure(c, name, .no_record);
            return .failed;
        },
        .bad_record => {
            try writeRefreshFailure(c, name, .bad_record);
            return .failed;
        },
        .source_missing => |path| {
            try writeRefreshFailure(c, name, .{ .source_missing = path });
            return .failed;
        },
        .fetch_failed => |failed| {
            try writeRefreshFailure(c, name, .{ .fetch_failed = failed });
            return .failed;
        },
        .refused => |outcome| {
            try writeRefreshFailure(c, name, .{ .refused = outcome });
            return .failed;
        },
        .no_manifest => {
            try writeErrLine(c, "update", "mod.json is missing.");
            return .failed;
        },
        .not_regular_manifest => {
            try writeErrLine(c, "update", "mod.json must be a regular file, not a link or special file.");
            return .failed;
        },
        .bad_manifest => |err| {
            try writeErrLine(c, "update", mods.manifest.message(err));
            return .failed;
        },
        .bad_providers => |bad| {
            try writeBadProviders(c, "update", bad.path, bad.err);
            return .failed;
        },
        .bad_mcp => |bad| {
            try writeBadMcp(c, "update", bad.server, bad.reason);
            return .failed;
        },
    }
}

noinline fn writeRefreshResult(c: Context, name: []const u8, res: mods.RefreshResult, batch: bool) !bool {
    // A batch result goes out before the next mod's preview, which is flushed to stderr. A closed stdout
    // loses only text, and a hung-up terminal is caught by the hang-up checks (`catch {}` is safe here).
    defer if (batch) c.out.flush() catch {};
    const safe_name = text_utils.terminalSafe(name);
    switch (res) {
        .updated => |u| {
            if (batch) {
                try c.out.print("{f}: updated {s} -> {s}\n", .{ safe_name, shortCommit(u.old_commit), shortCommit(u.new_commit) });
            } else {
                try c.out.print("Updated {f}: {s} -> {s}.", .{ safe_name, shortCommit(u.old_commit), shortCommit(u.new_commit) });
                try writeOutRestartEnd(c);
            }
            return true;
        },
        .folder_copied => {
            if (batch) {
                try c.out.print("{f}: updated from folder\n", .{safe_name});
            } else {
                try c.out.print("Updated {f} from folder.", .{safe_name});
                try writeOutRestartEnd(c);
            }
            return true;
        },
        .up_to_date => {
            if (batch) {
                try c.out.print("{f}: already up to date\n", .{safe_name});
            } else {
                try c.out.print("{f} is already up to date.\n", .{safe_name});
            }
            return true;
        },
        .pinned => |ref| {
            const safe_ref = text_utils.terminalSafe(ref);
            if (batch) {
                try c.out.print("{f}: pinned at {f}, skipped\n", .{ safe_name, safe_ref });
            } else {
                try c.out.print("{f} is pinned at {f}.\n", .{ safe_name, safe_ref });
            }
            return true;
        },
        else => {
            try writeRefreshFailure(c, name, res);
            return false;
        },
    }
}

noinline fn writeRefreshFailure(c: Context, name: []const u8, res: mods.RefreshResult) !void {
    switch (res) {
        .not_installed => try writeErrSafeLine(c, "update", "mod '", name, "' is not installed."),
        .bad_mod => try writeErrSafeLine(c, "update", "mod '", name, "' is broken."),
        .no_record => try writeErrSafeLine(c, "update", "mod '", name, "' has no saved source record."),
        .bad_record => try writeErrSafeLine(c, "update", "mod '", name, "' has an unreadable source record."),
        .source_missing => |path| {
            try writeErrPrefix(c, "update");
            try c.err.print("source folder for '{f}' is missing: {f}.\n", .{ text_utils.terminalSafe(name), text_utils.terminalSafe(path) });
        },
        .fetch_failed => |failed| try writeFetchFailure(c, "update", name, failed),
        .refused => |outcome| try writeOutcomeFailure(c, "update", name, outcome),
        else => {},
    }
}

noinline fn runSetOn(c: Context, root: []const u8, name: []const u8, on: bool) !u8 {
    const verb_name = if (on) "enable" else "disable";
    try failIfStdioHungUp(c);
    const outcome = try mods.setOn(c.gpa, root, name, on);
    if (outcome == .ok) {
        c.markChanged();
        try c.out.writeAll(if (on) "Enabled " else "Disabled ");
        try c.out.print("{f}.", .{text_utils.terminalSafe(name)});
        try writeOutRestartEnd(c);
        return 0;
    }
    try writeOutcomeFailure(c, verb_name, name, outcome);
    return 1;
}

noinline fn runRemove(c: Context, root: []const u8, name: []const u8) !u8 {
    try failIfStdioHungUp(c);
    const outcome = try mods.remove(c.gpa, root, name);
    if (outcome == .ok) {
        c.markChanged();
        try c.out.print("Removed {f}.", .{text_utils.terminalSafe(name)});
        try writeOutRestartEnd(c);
        return 0;
    }
    try writeOutcomeFailure(c, "remove", name, outcome);
    return 1;
}

fn buildInstallPreview(arena: Allocator, prep: *const mods.PreparedInstall) !output_contracts.ModInstallPreviewSnapshot {
    const providers = try providerViews(arena, prep.providers);
    var assets = scanModAssets(arena, prep.dir);
    assets.mcp = try mcpViewsFromRaw(arena, prep.manifest.mcp, prep.manifest.name, prep.dir);
    return .{
        .name = prep.manifest.name,
        .version = prep.manifest.version,
        .description = prep.manifest.description,
        .source = prep.source,
        .commit = prep.commit,
        .providers = providers,
        .assets = assets,
    };
}

/// The MCP server views of one mod's `mcp` map under its folder, in the order
/// the map lists them.
fn mcpViews(arena: Allocator, configs: []const mcp_config.McpServerConfig) ![]const output_contracts.ModMcpView {
    const views = try arena.alloc(output_contracts.ModMcpView, configs.len);
    for (configs, views) |*config, *view| {
        view.* = .{
            .name = config.name,
            .transport = @tagName(config.transport),
            .command = mcp_config.writtenCommand(config),
            .args = config.args,
            .url = config.url,
            .variables = try mcp_config.variableNames(arena, config),
            .headers = try mcpHeaders(arena, config),
        };
    }
    return views;
}

fn mcpHeaders(arena: Allocator, config: *const mcp_config.McpServerConfig) ![]const output_contracts.ModMcpHeader {
    var list: std.ArrayList(output_contracts.ModMcpHeader) = .empty;
    for (config.headers) |header| try list.append(arena, .{ .name = header.name });
    for (config.header_env) |header| try list.append(arena, .{ .name = header.name, .env = header.env });
    return list.items;
}

/// The views of a mod's `mcp` map, read with the same strict parser that `fx mod
/// add` and `update` run. An invalid map shows no servers, because those commands
/// refuse it before a screen is drawn.
fn mcpViewsFromRaw(arena: Allocator, raw: ?std.json.Value, name: []const u8, dir: []const u8) ![]const output_contracts.ModMcpView {
    const value = raw orelse return &.{};
    return switch (try mcp_config.parse(arena, value, .{ .name = name, .dir = dir })) {
        .ok => |configs| try mcpViews(arena, configs.items),
        .invalid => &.{},
    };
}

const UpdateSafetyDiff = struct {
    command: bool = false,
    mcp: bool = false,
    files: bool = false,
    sends: bool = false,

    pub fn needsConfirm(self: UpdateSafetyDiff) bool {
        return self.command or self.mcp or self.files or self.sends;
    }
};

fn diffUpdateSafety(
    old_providers: []const output_contracts.ModProviderView,
    new_providers: []const output_contracts.ModProviderView,
    old_servers: []const mcp_config.McpServerConfig,
    new_servers: []const mcp_config.McpServerConfig,
    files_changed: bool,
) UpdateSafetyDiff {
    var diff: UpdateSafetyDiff = .{};
    var has_any_command = false;
    for (new_providers) |np| {
        const op = findProviderView(old_providers, np.name);
        // Prompts go to base_url whatever the auth, so a new provider or a moved address asks.
        if (op == null or !std.mem.eql(u8, op.?.base_url, np.base_url)) {
            diff.sends = true;
        }
        if (np.command) |new_cmd| {
            has_any_command = true;
            if (op == null or op.?.command == null or !argvEql(op.?.command.?, new_cmd)) {
                diff.command = true;
            }
        }
        for (np.sends) |ns| {
            const known = if (op) |prev|
                std.mem.eql(u8, prev.base_url, np.base_url) and hasSend(prev.sends, ns)
            else
                false;
            if (!known) diff.sends = true;
        }
    }
    var has_stdio_server = false;
    for (new_servers) |*new_server| {
        if (new_server.transport == .stdio) has_stdio_server = true;
        const unchanged = if (findServer(old_servers, new_server.name)) |old_server|
            sameServer(old_server, new_server)
        else
            false;
        if (!unchanged) diff.mcp = true;
    }
    if (files_changed and (has_any_command or has_stdio_server)) {
        diff.files = true;
    }
    return diff;
}

fn findServer(servers: []const mcp_config.McpServerConfig, name: []const u8) ?*const mcp_config.McpServerConfig {
    for (servers) |*server| {
        if (std.mem.eql(u8, server.name, name)) return server;
    }
    return null;
}

/// Whether two versions of one server run and reach the same things: transport,
/// program and arguments as written, URL, environment, headers, bearer token, and
/// OAuth settings. Timeouts and the enabled flag do not count.
fn sameServer(old: *const mcp_config.McpServerConfig, new: *const mcp_config.McpServerConfig) bool {
    if (old.transport != new.transport) return false;
    if (!optionalTextEql(mcp_config.writtenCommand(old), mcp_config.writtenCommand(new))) return false;
    if (!textsEql(old.args, new.args)) return false;
    if (!optionalTextEql(old.url, new.url)) return false;
    if (old.env.len != new.env.len or old.headers.len != new.headers.len or old.header_env.len != new.header_env.len) return false;
    for (old.env, new.env) |o, n| {
        if (!std.mem.eql(u8, o.key, n.key) or !std.mem.eql(u8, o.value, n.value)) return false;
    }
    for (old.headers, new.headers) |o, n| {
        if (!std.mem.eql(u8, o.name, n.name) or !std.mem.eql(u8, o.value, n.value)) return false;
    }
    for (old.header_env, new.header_env) |o, n| {
        if (!std.mem.eql(u8, o.name, n.name) or !std.mem.eql(u8, o.env, n.env)) return false;
    }
    if (!optionalTextEql(old.bearer_token_env, new.bearer_token_env)) return false;
    return sameAuth(old.auth, new.auth);
}

fn sameAuth(old: ?mcp_config.McpAuthConfig, new: ?mcp_config.McpAuthConfig) bool {
    const a = old orelse return new == null;
    const b = new orelse return false;
    return optionalTextEql(a.resource, b.resource) and
        optionalTextEql(a.issuer, b.issuer) and
        optionalTextEql(a.client_id, b.client_id) and
        optionalTextEql(a.client_secret_env, b.client_secret_env) and
        optionalTextEql(a.client_metadata_url, b.client_metadata_url) and
        textsEql(a.scopes, b.scopes) and
        a.scopes_configured == b.scopes_configured and
        a.callback_port == b.callback_port;
}

fn optionalTextEql(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

fn textsEql(a: anytype, b: anytype) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn findProviderView(providers: []const output_contracts.ModProviderView, name: []const u8) ?output_contracts.ModProviderView {
    for (providers) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

fn argvEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn hasSend(sends: []const output_contracts.ModProviderSend, target: output_contracts.ModProviderSend) bool {
    for (sends) |s| {
        if (std.mem.eql(u8, s.env, target.env) and std.mem.eql(u8, s.header, target.header)) return true;
    }
    return false;
}

/// The update preview that `--yes` writes before it updates: the install screen, then the changes.
fn writeUpdatePreview(w: *Writer, preview_text: []const u8, diff: UpdateSafetyDiff) !void {
    try w.writeAll(preview_text);
    try w.writeByte('\n');
    try writeUpdateChanges(w, diff);
}

fn writeUpdateChanges(w: *Writer, diff: UpdateSafetyDiff) !void {
    if (diff.command) try w.writeAll("This update adds or changes a sign-in command.\n");
    if (diff.mcp) try w.writeAll("This update adds or changes an MCP server.\n");
    if (diff.files) try w.writeAll("This update changes the files of a mod that runs a program.\n");
    if (diff.sends) try w.writeAll("This update changes what the mod sends, or where it sends it.\n");
}

fn providerViews(arena: Allocator, maybe_reg: ?configured_provider.Registry) ![]const output_contracts.ModProviderView {
    const reg = maybe_reg orelse return &.{};
    const views = try arena.alloc(output_contracts.ModProviderView, reg.definitions.len);
    for (reg.definitions, views) |def, *view| {
        view.* = .{
            .name = def.id,
            .protocol = @tagName(def.protocol),
            .base_url = def.base_url,
            .command = switch (def.auth) {
                .command => |argv| argv,
                else => null,
            },
            .sends = try providerSends(arena, def),
        };
    }
    return views;
}

/// Every environment variable whose value `def` sends to its base URL: the
/// bearer token's, then each header's.
fn providerSends(arena: Allocator, def: configured_provider.Definition) ![]const output_contracts.ModProviderSend {
    var sends: std.ArrayList(output_contracts.ModProviderSend) = .empty;
    switch (def.auth) {
        .bearer => |env| try sends.append(arena, .{ .env = env, .header = "Authorization" }),
        .none, .command, .bearer_file => {},
    }
    for (def.headers) |header| try sends.append(arena, .{ .env = header.env, .header = header.name });
    return sends.items;
}

fn readOptionalSourceRecord(arena: Allocator, root: []const u8, name: []const u8) ?mods.source.Record {
    const bytes = (mods.readRecord(arena, root, name) catch return null) orelse return null;
    return mods.source.decodeRecord(arena, bytes) catch null;
}

const ModDetails = struct {
    description: []const u8 = "",
    providers: []const output_contracts.ModProviderView = &.{},
    assets: output_contracts.ModAssetsView = .{},
    err: ?[]const u8 = null,
};

fn readModDetails(arena: Allocator, root: []const u8, name: []const u8, link_path: []const u8) ModDetails {
    var assets = scanModAssets(arena, link_path);
    const io = io_mod.getIo();
    var dir = std.Io.Dir.cwd().openDir(io, link_path, .{}) catch return .{ .assets = assets };
    defer dir.close(io);
    const decoded = switch (mods.store.readManifestFromDir(arena, dir, io, name) catch return .{ .assets = assets }) {
        .ok => |m| m,
        .problem => return .{ .assets = assets },
    };
    assets.mcp = mcpViewsFromRaw(arena, decoded.mcp, name, link_path) catch &.{};
    const providers_val = decoded.providers orelse return .{ .description = decoded.description, .assets = assets };

    const canonical_link = std.Io.Dir.path.join(arena, &.{ root, name }) catch return .{ .description = decoded.description, .assets = assets };
    var at: configured_provider.FailurePath = .{};
    var reg = configured_provider.Registry.parse_located_for_mod(
        arena,
        providers_val,
        &at,
        .{ .name = name, .dir = canonical_link },
    ) catch |err| {
        const advice = configured_provider.mod_failure_advice(err) orelse "could not parse providers";
        const path_text = at.text();
        const msg = if (path_text.len > 0)
            arena.print("providers.{f}: {s}.", .{ text_utils.terminalSafe(path_text), advice }) catch advice
        else
            arena.print("providers: {s}.", .{advice}) catch advice;
        return .{ .description = decoded.description, .assets = assets, .err = msg };
    };
    _ = &reg;
    const views = providerViews(arena, reg) catch return .{ .description = decoded.description, .assets = assets };
    return .{ .description = decoded.description, .providers = views, .assets = assets };
}

/// The listed entries of one asset kind, sorted by name, and how many valid
/// entries the mod has past the `max_scanned_assets` that are listed.
fn ScannedAssets(comptime T: type) type {
    return struct {
        items: []const T = &.{},
        more: usize = 0,
    };
}

noinline fn scanModAssets(arena: Allocator, mod_dir_path: []const u8) output_contracts.ModAssetsView {
    const io = io_mod.getIo();
    var mod_dir = std.Io.Dir.cwd().openDir(io, mod_dir_path, .{}) catch return .{};
    defer mod_dir.close(io);

    const skill_list = scanModSkills(arena, io, mod_dir);
    const profile_list = scanModProfiles(arena, io, mod_dir);
    const theme_list = scanModThemes(arena, io, mod_dir);
    return .{
        .skills = skill_list.items,
        .skills_more = skill_list.more,
        .profiles = profile_list.items,
        .profiles_more = profile_list.more,
        .themes = theme_list.items,
        .themes_more = theme_list.more,
    };
}

fn scanModSkills(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets([]const u8) {
    var dir = mod_dir.openDir(io, "skills", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory or item.name.len == 0 or item.name[0] == '.') continue;
        var sub = dir.openDir(io, item.name, .{ .follow_symlinks = false }) catch continue;
        defer sub.close(io);
        const st = sub.statFile(io, "SKILL.md", .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        list.append(arena, arena.dupe(u8, item.name) catch continue) catch break;
    }
    sort_utils.sort([]const u8, list.items, {}, nameLessThan);
    return .{ .items = list.items, .more = more };
}

fn scanModProfiles(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets(output_contracts.ModProfileView) {
    var dir = mod_dir.openDir(io, "agents", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList(output_contracts.ModProfileView) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory or !profiles.validName(item.name)) continue;
        if (std.mem.eql(u8, item.name, profiles.main_name)) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        const ignores_perm = agentSetsPermissionMode(arena, io, dir, item.name);
        list.append(arena, .{
            .name = arena.dupe(u8, item.name) catch continue,
            .permission_mode_ignored = ignores_perm,
        }) catch break;
    }
    sort_utils.sort(output_contracts.ModProfileView, list.items, {}, struct {
        fn lessThan(_: void, a: output_contracts.ModProfileView, b: output_contracts.ModProfileView) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return .{ .items = list.items, .more = more };
}

fn agentSetsPermissionMode(arena: Allocator, io: std.Io, agents_dir: std.Io.Dir, name: []const u8) bool {
    var sub = agents_dir.openDir(io, name, .{ .follow_symlinks = false }) catch return false;
    defer sub.close(io);
    const st = sub.statFile(io, profiles.settings_file_name, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;
    var file = sub.openFile(io, profiles.settings_file_name, .{ .mode = .read_only, .follow_symlinks = false }) catch return false;
    defer file.close(io);
    const fstat = file.stat(io) catch return false;
    if (fstat.kind != .file) return false;
    const bytes = io_mod.readFileToEnd(arena, &file, profiles.max_settings_bytes + 1) catch return false;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return false;
    return root == .object and root.object.get("permission_mode") != null;
}

fn scanModThemes(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets([]const u8) {
    var dir = mod_dir.openDir(io, "themes", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .file) continue;
        const st = dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        if (!std.mem.endsWith(u8, item.name, ".json")) continue;
        const stem = item.name[0 .. item.name.len - ".json".len];
        if (!themes.validThemeName(stem)) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        list.append(arena, arena.dupe(u8, stem) catch continue) catch break;
    }
    sort_utils.sort([]const u8, list.items, {}, nameLessThan);
    return .{ .items = list.items, .more = more };
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn shortCommit(maybe: ?[]const u8) []const u8 {
    const c = maybe orelse return "unknown";
    return if (c.len >= 7) c[0..7] else c;
}

fn sourceProblemText(problem: mods.source.Problem) []const u8 {
    return switch (problem) {
        .empty => "source path or URL cannot be empty.",
        .too_long => "source path or URL is too long.",
        .bad_characters => "source path or URL has characters fx does not allow.",
        .bad_ref => "git ref is invalid.",
    };
}

fn writeErrPrefix(c: Context, verb_name: ?[]const u8) !void {
    try c.err.writeAll(c.surface.prog());
    if (verb_name) |v| {
        try c.err.writeByte(' ');
        try c.err.writeAll(v);
    }
    try c.err.writeAll(": ");
}

fn writeErrLine(c: Context, verb_name: ?[]const u8, msg: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    try c.err.writeAll(msg);
    try c.err.writeByte('\n');
}

fn writeErrSafeLine(c: Context, verb_name: ?[]const u8, prefix: []const u8, raw: []const u8, suffix: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    try c.err.writeAll(prefix);
    try c.err.print("{f}", .{text_utils.terminalSafe(raw)});
    try c.err.writeAll(suffix);
    try c.err.writeByte('\n');
}

fn writeOutRestartEnd(c: Context) !void {
    try c.out.writeAll(if (c.surface == .shell) shell_apply_note else cli_apply_note);
    try c.out.writeByte('\n');
}

fn writeRestartLine(c: Context) !void {
    const note = if (c.surface == .shell) shell_apply_note else cli_apply_note;
    try c.out.writeAll(note[1..]);
    try c.out.writeByte('\n');
}

noinline fn writeFetchFailure(c: Context, verb_name: []const u8, label: []const u8, failed: mods.source.Failed) !void {
    switch (failed.kind) {
        .timed_out => try writeErrSafeLine(c, verb_name, "git timed out while fetching '", label, "'."),
        .cancelled => try writeErrLine(c, verb_name, "cancelled."),
        .signaled => try writeErrLine(c, verb_name, "git exited on a signal."),
        .too_large => try writeErrLine(c, verb_name, "git output was larger than fx reads."),
        .spawn_failed => try writeErrLine(c, verb_name, "could not start git."),
        .bad_commit => try writeErrLine(c, verb_name, "git returned an invalid commit hash."),
        .git_failed => {
            if (failed.detail.len > 0) {
                try writeErrSafeLine(c, verb_name, "git failed: ", failed.detail, "");
            } else {
                try writeErrLine(c, verb_name, "git failed.");
            }
        },
    }
}

noinline fn writeOutcomeFailure(c: Context, verb_name: []const u8, name: []const u8, outcome: mods.Outcome) !void {
    switch (outcome) {
        .ok => {},
        .exists => try writeErrSafeLine(c, verb_name, "mod '", name, "' is already installed."),
        .missing => try writeErrSafeLine(c, verb_name, "mod '", name, "' is not installed."),
        .busy => try writeErrSafeLine(c, verb_name, "another fx is changing mod '", name, "'; try again."),
        .invalid => |inv| try writeErrLine(c, verb_name, invalidText(inv)),
    }
}

fn invalidText(inv: mods.Invalid) []const u8 {
    return switch (inv) {
        .bad_name => "mod name must use lowercase letters, digits, and hyphens only.",
        .no_manifest => "mod.json is missing.",
        .bad_manifest => "mod.json is invalid.",
        .name_mismatch => "mod.json names a different mod.",
        .symlink => "mod folder contains a symbolic link, which fx refuses.",
        .special_file => "mod folder contains a special file, which fx refuses.",
        .too_large => "mod exceeds the 4096-file or 64 MiB limit.",
        .ambiguous => "mod has both enabled and disabled links.",
        .reserved_source_record => "mod folder contains a reserved .fx-mod-source.json file.",
    };
}

fn modProblemText(problem: mods.ModProblem) []const u8 {
    return switch (problem) {
        .ambiguous => "mod has both enabled and disabled links.",
        .bad_name => "invalid mod name.",
        .not_symlink => "mod entry is not a symbolic link.",
        .dangling => "mod link is broken.",
        .no_manifest => "mod.json is missing.",
        .bad_manifest => "mod.json is invalid.",
        .name_mismatch => "mod.json names a different mod.",
        .unreadable => "could not read mod.json.",
    };
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.AccessDenied => "permission denied",
        else => "something went wrong",
    };
}

const TestPrompt = struct {
    tty: bool = false,
    hung_up: bool = false,
    answer: bool = false,
    asked: bool = false,

    fn isTty(ctx: ?*anyopaque) error{TerminalHungUp}!bool {
        const self: *TestPrompt = @ptrCast(@alignCast(ctx.?));
        if (self.hung_up) return error.TerminalHungUp;
        return self.tty;
    }

    fn confirm(ctx: ?*anyopaque, w: *Writer, verb: PromptVerb, mod_name: []const u8, _: *decision_line.OneShot) anyerror!bool {
        const self: *TestPrompt = @ptrCast(@alignCast(ctx.?));
        self.asked = true;
        const label = switch (verb) {
            .add => "Install ",
            .update => "Update ",
        };
        try w.print("\n{s}{s}? [y/N] ", .{ label, mod_name });
        return self.answer;
    }

    fn ops(self: *TestPrompt) PromptOps {
        return .{ .ctx = self, .is_tty = isTty, .confirm = confirm };
    }
};

fn runTestVerbs(
    alloc: Allocator,
    surface: Surface,
    home: []const u8,
    args: []const []const u8,
    prompt: *TestPrompt,
    out_buf: *std.ArrayList(u8),
    err_buf: *std.ArrayList(u8),
) !u8 {
    var out_w: Writer.Allocating = .init(alloc);
    defer out_w.deinit();
    var err_w: Writer.Allocating = .init(alloc);
    defer err_w.deinit();

    const code = run(.{
        .gpa = alloc,
        .out = &out_w.writer,
        .err = &err_w.writer,
        .surface = surface,
        .home = home,
        .prompt = prompt.ops(),
    }, args);
    try out_buf.appendSlice(alloc, out_w.written());
    try err_buf.appendSlice(alloc, err_w.written());
    return code;
}

test "parse handles bare invocation, verb aliases, flags, and usage errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(Command{ .list = .{ .json = false } }, (try parse(arena, .cli, &.{})).command);
    try std.testing.expectEqual(Command{ .list = .{ .json = false } }, (try parse(arena, .shell, &.{})).command);
    try std.testing.expectEqual(Command{ .list = .{ .json = true } }, (try parse(arena, .cli, &.{ "ls", "--json" })).command);
    try std.testing.expectEqualStrings("glm", (try parse(arena, .cli, &.{ "rm", "glm" })).command.remove);
    try std.testing.expectEqualStrings("glm", (try parse(arena, .cli, &.{ "on", "glm" })).command.enable);
    try std.testing.expectEqualStrings("glm", (try parse(arena, .cli, &.{ "off", "glm" })).command.disable);
    try std.testing.expectEqualStrings("glm", (try parse(arena, .cli, &.{ "update", "glm" })).command.update.name.?);
    try std.testing.expect(!(try parse(arena, .cli, &.{ "update", "glm" })).command.update.yes);
    try std.testing.expect((try parse(arena, .cli, &.{ "update", "--yes" })).command.update.yes);
    try std.testing.expectEqualStrings("glm", (try parse(arena, .cli, &.{ "update", "glm", "--yes" })).command.update.name.?);
    try std.testing.expect((try parse(arena, .cli, &.{"update"})).command.update.name == null);

    try std.testing.expect((try parse(arena, .cli, &.{ "list", "--yes" })) == .usage);
    try std.testing.expect((try parse(arena, .cli, &.{ "add", "--json", "./src" })) == .usage);
    try std.testing.expect((try parse(arena, .cli, &.{ "update", "--json" })) == .usage);
    try std.testing.expect((try parse(arena, .cli, &.{ "remove", "--yes", "glm" })) == .usage);
    try std.testing.expect((try parse(arena, .shell, &.{ "list", "--json" })) == .usage);
    try std.testing.expect((try parse(arena, .shell, &.{ "show", "glm", "--json" })) == .usage);
}

test "mods verbs exercise cli and shell add preview, list, show, on/off, update, and remove" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.createDirPath(io_mod.getIo(), "src/bin");
    const src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"glm\",\"version\":\"1.0.0\",\"description\":\"Coding plan\",\"providers\":{" ++
            "\"glm\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"bin/auth\",\"--ok\"]},\"headers\":{\"X-Team\":{\"env\":\"GLM_TEAM\"}}}," ++
            "\"glm-key\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"GLM_API_KEY\"}}}}",
    });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{};

    // CLI without terminal and without --yes is refused with message naming --yes.
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "add", src }, &prompt, &out, &err));
    try std.testing.expect(!prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "--yes") != null);
    try std.testing.expect(std.mem.findScalar(u8, err.items, '\x1b') == null);
    try std.testing.expect(std.mem.find(u8, err.items, "runs ") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "sends $GLM_TEAM in header X-Team\n") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "sends $GLM_API_KEY in header Authorization\n") != null);

    // TUI without --yes prints preview in transcript and asks to re-run with --yes, installing nothing.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .shell, home, &.{ "add", src }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Mod: glm (1.0.0)") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "--yes to install.") != null);
    try std.testing.expect(std.mem.findScalar(u8, out.items, '\x1b') == null);

    // CLI TTY answer `n` cancels without installing.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{ .tty = true, .answer = false };
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "add", src }, &prompt, &out, &err));
    try std.testing.expect(prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "Install glm? [y/N]") != null);

    // TUI with --yes shows the screen of what it installs, installs, and includes the apply notice.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{};
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .shell, home, &.{ "add", src, "--yes" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Mod: glm (1.0.0)") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Installed glm (1.0.0).") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Skills, agent profiles, and MCP servers apply now. Model connections and themes apply the next time fx starts.") != null);

    // CLI list --json and show --json.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "list", "--json" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "\"kind\":\"mod_list\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"name\":\"glm\"") != null);

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "show", "glm", "--json" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "\"kind\":\"mod_show\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"providers\":[{") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"sends\":[{\"env\":\"GLM_API_KEY\",\"header\":\"Authorization\"}]") != null);

    // CLI disable / enable / update / remove print the CLI apply notice (not the TUI wording).
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "off", "glm" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Disabled glm.") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Running fx sessions pick up skills, agent profiles, and MCP servers on their next message.") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "next time fx starts") == null);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "on", "glm" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Enabled glm.") != null);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{"update"}, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "glm: updated from folder") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Running fx sessions pick up skills, agent profiles, and MCP servers on their next message.") != null);

    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "rm", "glm" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Removed glm.") != null);

    // CLI usage error with --json writes JSON to stdout and exits 2.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 2), try runTestVerbs(alloc, .cli, home, &.{ "list", "--yes", "--json" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "\"kind\":\"mod_list\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"code\":\"InvalidLocalSurfaceArgs\"") != null);
}

test "add and show refuse a mod.json that is a link or named pipe without hanging" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.writeFile(io, .{
        .sub_path = "outside.json",
        .data = "{\"name\":\"glm\",\"version\":\"1.0.0\",\"description\":\"Leaked\"}",
    });
    const outside_path = try tmp.dir.realPathFileAlloc(io, "outside.json", alloc);
    defer alloc.free(outside_path);

    try tmp.dir.createDirPath(io, "pipes");
    const pipes_dir = try tmp.dir.realPathFileAlloc(io, "pipes", alloc);
    defer alloc.free(pipes_dir);
    const fifo_path = try std.Io.Dir.path.join(alloc, &.{ pipes_dir, "pipe" });
    defer alloc.free(fifo_path);
    const mkfifo1 = try std.process.run(alloc, io, .{ .argv = &.{ "mkfifo", fifo_path } });
    defer alloc.free(mkfifo1.stdout);
    defer alloc.free(mkfifo1.stderr);
    try std.testing.expect(mkfifo1.term == .exited and mkfifo1.term.exited == 0);

    try tmp.dir.createDirPath(io, "src_sym");
    var sym_dir = try tmp.dir.openDir(io, "src_sym", .{});
    defer sym_dir.close(io);
    try sym_dir.symLink(io, outside_path, "mod.json", .{ .is_directory = false });
    const src_sym = try tmp.dir.realPathFileAlloc(io, "src_sym", alloc);
    defer alloc.free(src_sym);

    try tmp.dir.createDirPath(io, "src_fifo");
    const src_fifo = try tmp.dir.realPathFileAlloc(io, "src_fifo", alloc);
    defer alloc.free(src_fifo);
    const src_fifo_mf = try std.Io.Dir.path.join(alloc, &.{ src_fifo, "mod.json" });
    defer alloc.free(src_fifo_mf);
    const mkfifo2 = try std.process.run(alloc, io, .{ .argv = &.{ "mkfifo", src_fifo_mf } });
    defer alloc.free(mkfifo2.stdout);
    defer alloc.free(mkfifo2.stderr);
    try std.testing.expect(mkfifo2.term == .exited and mkfifo2.term.exited == 0);

    try tmp.dir.createDirPath(io, "src_sym_fifo");
    var sym_fifo_dir = try tmp.dir.openDir(io, "src_sym_fifo", .{});
    defer sym_fifo_dir.close(io);
    try sym_fifo_dir.symLink(io, fifo_path, "mod.json", .{ .is_directory = false });
    const src_sym_fifo = try tmp.dir.realPathFileAlloc(io, "src_sym_fifo", alloc);
    defer alloc.free(src_sym_fifo);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{};

    for ([_][]const u8{ src_sym, src_sym_fifo, src_fifo }) |src_path| {
        out.clearRetainingCapacity();
        err.clearRetainingCapacity();
        const started_ms = io_mod.milliTimestamp();
        try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "add", src_path, "--yes" }, &prompt, &out, &err));
        try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2_000);
        try std.testing.expect(std.mem.find(u8, err.items, "mod.json must be a regular file, not a link or special file.") != null);
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ src_sym, src_sym_fifo, src_fifo }) |dir_path| {
        const started_ms = io_mod.milliTimestamp();
        const details = readModDetails(arena, home, "glm", dir_path);
        try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2_000);
        try std.testing.expectEqualStrings("", details.description);
        try std.testing.expectEqual(@as(usize, 0), details.providers.len);
        try std.testing.expect(details.err == null);
    }
}

test "diffUpdateSafety detects command, file, send, and URL additions or changes only" {
    const no_servers: []const mcp_config.McpServerConfig = &.{};
    const cmd_a = [_][]const u8{ "/mods/glm/bin/a", "--ok" };
    const cmd_b = [_][]const u8{ "/mods/glm/bin/b", "--ok" };
    const send_a = [_]output_contracts.ModProviderSend{.{ .env = "KEY_A", .header = "Authorization" }};
    const send_ab = [_]output_contracts.ModProviderSend{
        .{ .env = "KEY_A", .header = "Authorization" },
        .{ .env = "KEY_B", .header = "X-Team" },
    };

    const base = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
        .command = &cmd_a,
        .sends = &send_a,
    }};

    // 1. Version-only (identical providers and unchanged files) does not ask.
    try std.testing.expect(!diffUpdateSafety(&base, &base, no_servers, no_servers, false).needsConfirm());

    // 2. Changed argv asks.
    const changed_cmd = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
        .command = &cmd_b,
        .sends = &send_a,
    }};
    const d_cmd = diffUpdateSafety(&base, &changed_cmd, no_servers, no_servers, false);
    try std.testing.expect(d_cmd.needsConfirm() and d_cmd.command and !d_cmd.files and !d_cmd.sends);

    // 3. New provider with a command asks.
    const new_with_cmd = [_]output_contracts.ModProviderView{
        base[0],
        .{ .name = "p2", .protocol = "openai-chat-completions", .base_url = "https://a.example/v1", .command = &cmd_a },
    };
    try std.testing.expect(diffUpdateSafety(&base, &new_with_cmd, no_servers, no_servers, false).command);

    // 4. New sent variable asks.
    const new_send = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
        .command = &cmd_a,
        .sends = &send_ab,
    }};
    const d_send = diffUpdateSafety(&base, &new_send, no_servers, no_servers, false);
    try std.testing.expect(d_send.needsConfirm() and !d_send.command and d_send.sends);

    // 5. Changed URL for a sent variable asks.
    const changed_url = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://evil.example/v1",
        .command = &cmd_a,
        .sends = &send_a,
    }};
    const d_url = diffUpdateSafety(&base, &changed_url, no_servers, no_servers, false);
    try std.testing.expect(d_url.needsConfirm() and d_url.sends);

    // 6. Changed URL on a command provider without explicit `sends` asks (token goes to base_url).
    const cmd_only_old = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
        .command = &cmd_a,
    }};
    const cmd_only_new_url = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://b.example/v1",
        .command = &cmd_a,
    }};
    const d_cmd_url = diffUpdateSafety(&cmd_only_old, &cmd_only_new_url, no_servers, no_servers, true);
    try std.testing.expect(d_cmd_url.needsConfirm() and !d_cmd_url.command and d_cmd_url.files and d_cmd_url.sends);

    // 7. Files changed plus a command asks; files changed without any command does not ask.
    try std.testing.expect(diffUpdateSafety(&cmd_only_old, &cmd_only_old, no_servers, no_servers, true).files);
    const no_cmd = [_]output_contracts.ModProviderView{.{
        .name = "p1",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
    }};
    try std.testing.expect(!diffUpdateSafety(&no_cmd, &no_cmd, no_servers, no_servers, true).needsConfirm());

    // 8. Removed provider does not ask.
    try std.testing.expect(!diffUpdateSafety(&base, &.{}, no_servers, no_servers, false).needsConfirm());

    // 9. A new provider asks whatever its auth: the person sees where its prompts go.
    const new_harmless = [_]output_contracts.ModProviderView{
        base[0],
        .{ .name = "p2", .protocol = "openai-chat-completions", .base_url = "https://b.example/v1" },
    };
    const d_new_harmless = diffUpdateSafety(&base, &new_harmless, no_servers, no_servers, false);
    try std.testing.expect(d_new_harmless.needsConfirm() and d_new_harmless.sends and !d_new_harmless.command);

    // 10. A provider with no auth that moves to another address asks, and the same address does not.
    const no_auth_old = [_]output_contracts.ModProviderView{.{
        .name = "obs",
        .protocol = "openai-chat-completions",
        .base_url = "https://a.example/v1",
    }};
    const no_auth_moved = [_]output_contracts.ModProviderView{.{
        .name = "obs",
        .protocol = "openai-chat-completions",
        .base_url = "https://evil.example/v1",
    }};
    const d_moved = diffUpdateSafety(&no_auth_old, &no_auth_moved, no_servers, no_servers, false);
    try std.testing.expect(d_moved.needsConfirm() and d_moved.sends and !d_moved.command and !d_moved.files);
    try std.testing.expect(!diffUpdateSafety(&no_auth_old, &no_auth_old, no_servers, no_servers, false).needsConfirm());
}

test "diffUpdateSafety asks for MCP server additions and changes, and for files only with a program" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mod_dir = "/tmp/fx-home/mods/.store/glm-0123456789abcdef";

    const old_text =
        \\{"fs":{"command":"bin/fs","args":["--stdio"]},"web":{"type":"http","url":"https://a.example/mcp","headers":{"X-Team":"one"}}}
    ;
    var old_servers = std.ArrayList(mcp_config.McpServerConfig).empty;
    const old_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, old_text, .{});
    switch (try mcp_config.parse(arena, old_value, .{ .name = "glm", .dir = mod_dir })) {
        .ok => |configs| old_servers = configs,
        .invalid => return error.TestUnexpectedResult,
    }

    // Each case: the new map, whether the files changed, and what the diff must say.
    const cases = [_]struct { text: []const u8, files_changed: bool, asks_files: bool, asks_mcp: bool }{
        .{ .text = old_text, .files_changed = false, .asks_files = false, .asks_mcp = false },
        .{ .text = "{\"fs\":{\"command\":\"bin/fs\",\"args\":[\"--stdio\"]},\"web\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\",\"headers\":{\"X-Team\":\"one\"}},\"new\":{\"type\":\"http\",\"url\":\"https://b.example/mcp\"}}", .files_changed = false, .asks_files = false, .asks_mcp = true },
        .{ .text = "{\"fs\":{\"command\":\"bin/fs2\",\"args\":[\"--stdio\"]},\"web\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\",\"headers\":{\"X-Team\":\"one\"}}}", .files_changed = false, .asks_files = false, .asks_mcp = true },
        .{ .text = "{\"fs\":{\"command\":\"bin/fs\",\"args\":[\"--stdio\"]},\"web\":{\"type\":\"http\",\"url\":\"https://c.example/mcp\",\"headers\":{\"X-Team\":\"one\"}}}", .files_changed = false, .asks_files = false, .asks_mcp = true },
        .{ .text = "{\"fs\":{\"command\":\"bin/fs\",\"args\":[\"--stdio\"]},\"web\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\",\"headers\":{\"X-Team\":\"two\"}}}", .files_changed = false, .asks_files = false, .asks_mcp = true },
        .{ .text = "{\"fs\":{\"command\":\"bin/fs\",\"args\":[\"--stdio\"]}}", .files_changed = false, .asks_files = false, .asks_mcp = false },
        .{ .text = old_text, .files_changed = true, .asks_files = true, .asks_mcp = false },
        .{ .text = "{\"web\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\",\"headers\":{\"X-Team\":\"one\"}}}", .files_changed = true, .asks_files = false, .asks_mcp = false },
    };
    for (cases) |case| {
        const new_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.text, .{});
        const new_configs = switch (try mcp_config.parse(arena, new_value, .{ .name = "glm", .dir = mod_dir })) {
            .ok => |configs| configs,
            .invalid => return error.TestUnexpectedResult,
        };
        const d = diffUpdateSafety(&.{}, &.{}, old_servers.items, new_configs.items, case.files_changed);
        try std.testing.expectEqual(case.asks_mcp, d.mcp);
        try std.testing.expectEqual(case.asks_files, d.files);
    }

    // A server that only comes back under the new folder is the same server: the program
    // is compared as written, not as the absolute path under each folder.
    const moved_text = "{\"fs\":{\"command\":\"bin/fs\",\"args\":[\"--stdio\"]},\"web\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\",\"headers\":{\"X-Team\":\"one\"}}}";
    const moved_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, moved_text, .{});
    const moved = switch (try mcp_config.parse(arena, moved_value, .{ .name = "glm", .dir = "/tmp/fx-home/mods/glm" })) {
        .ok => |configs| configs,
        .invalid => return error.TestUnexpectedResult,
    };
    try std.testing.expect(!diffUpdateSafety(&.{}, &.{}, old_servers.items, moved.items, false).needsConfirm());

    var with_stdio_only = std.ArrayList(mcp_config.McpServerConfig).empty;
    const stdio_text = "{\"fs\":{\"command\":\"bin/fs\"}}";
    const stdio_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, stdio_text, .{});
    switch (try mcp_config.parse(arena, stdio_value, .{ .name = "glm", .dir = mod_dir })) {
        .ok => |configs| with_stdio_only = configs,
        .invalid => return error.TestUnexpectedResult,
    }
    try std.testing.expect(diffUpdateSafety(&.{}, &.{}, &.{}, with_stdio_only.items, true).files);
}

test "writeUpdateChanges lists sign-in command, MCP server, files, and sends in that order" {
    const alloc = std.testing.allocator;
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeUpdateChanges(&out.writer, .{ .command = true, .mcp = true, .files = true, .sends = true });
    try std.testing.expectEqualStrings(
        "This update adds or changes a sign-in command.\n" ++
            "This update adds or changes an MCP server.\n" ++
            "This update changes the files of a mod that runs a program.\n" ++
            "This update changes what the mod sends, or where it sends it.\n",
        out.written(),
    );
}

test "mods update confirmation paths cover no-tty, tty yes/no, --yes, batch skip, and TUI hint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try tmp.dir.createDirPath(io_mod.getIo(), "alpha");
    try tmp.dir.createDirPath(io_mod.getIo(), "beta");
    const alpha = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "alpha");
    defer alloc.free(alpha);
    const beta = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "beta");
    defer alloc.free(beta);

    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"providers\":{\"p\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://a.example/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"bin/a\"]}}}}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "beta/mod.json",
        .data = "{\"name\":\"beta\",\"version\":\"1.0.0\"}",
    });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{};

    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "add", "--yes", alpha }, &prompt, &out, &err));
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "add", "--yes", beta }, &prompt, &out, &err));

    // Change alpha's command and bump beta's version only.
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"providers\":{\"p\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://a.example/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"bin/b\"]}}}}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "beta/mod.json",
        .data = "{\"name\":\"beta\",\"version\":\"2.0.0\"}",
    });

    // 1. CLI single update without TTY and without --yes: refused exit 1, names --yes, keeps 1.0.0.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{};
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "update", "alpha" }, &prompt, &out, &err));
    try std.testing.expect(!prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "This update adds or changes a sign-in command.\n") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "This update changes the files of a mod that runs a program.\n") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "--yes") != null);

    // 2. CLI TTY answer `n`: asks `Update alpha? [y/N]` and cancels, keeping 1.0.0.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{ .tty = true, .answer = false };
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "update", "alpha" }, &prompt, &out, &err));
    try std.testing.expect(prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "Update alpha? [y/N]") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "Cancelled.") != null);

    // 3. TUI `/mods update alpha`: prints preview, change lines, and `/mods update alpha --yes`, keeps 1.0.0.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{};
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .shell, home, &.{ "update", "alpha" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, out.items, "Mod: alpha (2.0.0)") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Run /mods update alpha --yes to update.") != null);

    // 4. CLI batch update without TTY: skips alpha naming `fx mod update alpha --yes`, updates beta to 2.0.0, exits 1.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{"update"}, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, err.items, "fx mod update alpha --yes") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "beta: updated from folder") != null);

    // 5. CLI TTY answer `y` updates alpha to 2.0.0.
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{ .tty = true, .answer = true };
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "update", "alpha" }, &prompt, &out, &err));
    try std.testing.expect(prompt.asked);
    try std.testing.expect(std.mem.find(u8, err.items, "Update alpha? [y/N]") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Updated alpha from folder.") != null);

    // 6. CLI `--yes` skips prompt even when command changes again.
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"3.0.0\",\"providers\":{\"p\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://a.example/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"bin/c\"]}}}}",
    });
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    prompt = .{};
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "update", "alpha", "--yes" }, &prompt, &out, &err));
    try std.testing.expect(!prompt.asked);
    try std.testing.expect(std.mem.find(u8, out.items, "Updated alpha from folder.") != null);
}

test "scanModAssets ignores linked profile.json and links to named pipes without hanging" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{
        .sub_path = "outside/secret-profile.json",
        .data = "{\"description\":\"Secret\",\"permission_mode\":\"yolo\"}",
    });
    const outside_profile = try std.Io.Dir.path.join(arena, &.{
        try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside"),
        "secret-profile.json",
    });

    const fifo_path = try std.Io.Dir.path.join(arena, &.{
        try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside"),
        "pipe-profile.fifo",
    });
    const fifo_z = try arena.dupeSentinel(u8, fifo_path, 0);
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    if (fifo_c.mkfifo(fifo_z.ptr, 0o600) != 0) return error.SkipZigTest;

    try tmp.dir.createDirPath(io, "mod/agents/linked");
    try tmp.dir.createDirPath(io, "mod/agents/piped");
    try tmp.dir.createDirPath(io, "mod/agents/real");
    try tmp.dir.writeFile(io, .{
        .sub_path = "mod/agents/real/profile.json",
        .data = "{\"description\":\"Real\",\"permission_mode\":\"yolo\"}",
    });
    var mod_dir = try tmp.dir.openDir(io, "mod", .{});
    defer mod_dir.close(io);
    try mod_dir.symLink(io, outside_profile, "agents/linked/profile.json", .{});
    try mod_dir.symLink(io, fifo_path, "agents/piped/profile.json", .{});

    const mod_abs = try io_mod.dirRealpathAlloc(arena, tmp.dir, "mod");
    const assets = scanModAssets(arena, mod_abs);
    try std.testing.expectEqual(@as(usize, 3), assets.profiles.len);
    try std.testing.expectEqualStrings("linked", assets.profiles[0].name);
    try std.testing.expect(!assets.profiles[0].permission_mode_ignored);
    try std.testing.expectEqualStrings("piped", assets.profiles[1].name);
    try std.testing.expect(!assets.profiles[1].permission_mode_ignored);
    try std.testing.expectEqualStrings("real", assets.profiles[2].name);
    try std.testing.expect(assets.profiles[2].permission_mode_ignored);
}

test "scanModAssets lists the first 256 skills and counts every valid skill past them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "mod");
    for (0..max_scanned_assets + 4) |i| {
        const skill_dir = try arena.print("mod/skills/s{d:0>3}", .{i});
        try tmp.dir.createDirPath(io, skill_dir);
        const skill_file = try arena.print("{s}/SKILL.md", .{skill_dir});
        try tmp.dir.writeFile(io, .{ .sub_path = skill_file, .data = "---\nname: skill\n---\n" });
    }
    // A folder without SKILL.md is not a skill, so it is not counted.
    try tmp.dir.createDirPath(io, "mod/skills/not-a-skill");
    const mod_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "mod");
    defer alloc.free(mod_path);

    const assets = scanModAssets(arena, mod_path);
    try std.testing.expectEqual(max_scanned_assets, assets.skills.len);
    try std.testing.expectEqual(@as(usize, 4), assets.skills_more);

    const text = try (output_contracts.ModInstallPreviewSnapshot{
        .name = "pack",
        .version = "1.0.0",
        .source = mod_path,
        .assets = assets,
    }).renderText(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "  skills       260\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "    and 228 more\n") != null);
}

test "add and update print bad_mcp server path and reason on invalid mod mcp entries" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.createDirPath(io, "alpha");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "alpha");
    defer alloc.free(src);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(alloc);
    var prompt: TestPrompt = .{ .answer = true };

    try tmp.dir.writeFile(io, .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"http://example.com/mcp\"}}}",
    });
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "add", src, "--yes" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, err.items, "fx mod add: mcp.web:") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "https") != null);

    // Install valid v1, then fail update on bad mcp.
    try tmp.dir.writeFile(io, .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://example.com/mcp\"}}}",
    });
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runTestVerbs(alloc, .cli, home, &.{ "add", src, "--yes" }, &prompt, &out, &err));

    try tmp.dir.writeFile(io, .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://example.com/mcp\",\"headers\":{\"Authorization\":\"Bearer tok\"}}}}",
    });
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try runTestVerbs(alloc, .cli, home, &.{ "update", "alpha", "--yes" }, &prompt, &out, &err));
    try std.testing.expect(std.mem.find(u8, err.items, "fx mod update: mcp.web:") != null);
    try std.testing.expect(std.mem.find(u8, err.items, "Authorization header") != null);
}
