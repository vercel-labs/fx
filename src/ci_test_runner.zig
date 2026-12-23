//! Runtime-filtered test runner for cross-compiled CI unit test bundles
//! (`zig build install-test-bundle`).
//!
//! Preserves Zig 0.17.1's default `test_runner.zig` semantics per test:
//! per-test `std.testing.allocator_instance` leak detection, `std.testing.io_instance`,
//! `std.testing.log_level = .warn`, `log_err_count`, `error.SkipZigTest`,
//! error return traces, and `std.testing.fuzz` corpus replay.
//!
//! Adds runtime substring filtering (`--filter-file`, `--test-filter`),
//! `--list-tests` for the CI shard partition proof, `--test-timeout <sec>` via
//! an owned `std.Io.Threaded` watchdog task, `--results-file <path>`, and the
//! `build_test_env.zig` tmux isolation guard.

const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

pub const std_options: std.Options = .{
    .logFn = log,
};

var log_err_count: usize = 0;
const runner_threaded_io: Io = Io.Threaded.global_single_threaded.io();

/// Async-signal-safe fatal-signal reporter for POSIX CI test bundles.
/// Double-buffers the pre-formatted active test line (`" during test [i/N]: <name>\n"`)
/// so any thread catching SIGSEGV/SIGBUS/SIGABRT/SIGILL writes the running test
/// name and index to stderr with raw `write(2)` — no allocation, no locks —
/// before chaining to Zig's handler or restoring `SIG_DFL` and re-raising.
const FatalSignal = if (builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) struct {
    const posix = std.posix;
    const sigs = [_]posix.SIG{ .SEGV, .BUS, .ABRT, .ILL };
    const buf_cap = 1024;
    const idle_slot: u8 = 2;

    var slots: [2][buf_cap]u8 = undefined;
    var slot_lens: [2]usize = .{ 0, 0 };
    var active_slot: std.atomic.Value(u8) = .init(idle_slot);
    var next_slot: u8 = 0;

    var runner_pid: posix.pid_t = 0;
    var prev_actions: [sigs.len]posix.Sigaction = undefined;
    var handling: std.atomic.Value(bool) = .init(false);
    var alt_stack_mem: [32 * 1024]u8 align(16) = undefined;

    fn currentPid() posix.pid_t {
        return if (builtin.target.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
    }

    fn installAltStack() void {
        if (comptime builtin.target.os.tag == .linux) {
            const ss: std.os.linux.stack_t = .{
                .sp = &alt_stack_mem,
                .flags = 0,
                .size = alt_stack_mem.len,
            };
            _ = std.os.linux.sigaltstack(&ss, null);
        } else if (comptime @hasDecl(std.c, "sigaltstack") and @hasDecl(std.c, "stack_t")) {
            const ss: std.c.stack_t = .{
                .sp = &alt_stack_mem,
                .flags = 0,
                .size = alt_stack_mem.len,
            };
            _ = std.c.sigaltstack(&ss, null);
        }
    }

    fn install() void {
        runner_pid = currentPid();
        handling.store(false, .release);
        active_slot.store(idle_slot, .release);
        installAltStack();
        const act: posix.Sigaction = .{
            .handler = .{ .sigaction = handle },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.SIGINFO | posix.SA.ONSTACK,
        };
        for (sigs, &prev_actions) |sig, *prev| {
            posix.sigaction(sig, &act, prev);
        }
    }

    fn uninstall() void {
        active_slot.store(idle_slot, .release);
        for (sigs, &prev_actions) |sig, *prev| {
            posix.sigaction(sig, prev, null);
        }
    }

    fn setActive(index: usize, total: usize, test_name: []const u8) void {
        const slot = next_slot;
        const dst = &slots[slot];
        const prefix = std.mem.print(dst[0 .. buf_cap - 1], " during test [{d}/{d}]: ", .{ index, total }) catch return;
        const avail = (buf_cap - 1) - prefix.len;
        const copy_len = @min(test_name.len, avail);
        @memcpy(dst[prefix.len .. prefix.len + copy_len], test_name[0..copy_len]);
        const end = prefix.len + copy_len;
        dst[end] = '\n';
        slot_lens[slot] = end + 1;
        active_slot.store(slot, .release);
        next_slot = slot ^ 1;
    }

    fn clearActive() void {
        active_slot.store(idle_slot, .release);
    }

    fn writeStderrRaw(bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = posix.system.write(posix.STDERR_FILENO, bytes[off..].ptr, bytes.len - off);
            if (comptime builtin.target.os.tag == .linux) {
                const signed: isize = @bitCast(rc);
                if (signed <= 0) {
                    if (posix.errno(rc) == .INTR) continue;
                    return;
                }
                off += @intCast(signed);
            } else {
                if (rc <= 0) {
                    if (posix.errno(rc) == .INTR) continue;
                    return;
                }
                off += @intCast(rc);
            }
        }
    }

    fn signalLabel(sig: posix.SIG) []const u8 {
        return switch (sig) {
            .SEGV => comptime std.fmt.comptimePrint("SIGSEGV ({d})", .{@backingInt(posix.SIG.SEGV)}),
            .BUS => comptime std.fmt.comptimePrint("SIGBUS ({d})", .{@backingInt(posix.SIG.BUS)}),
            .ABRT => comptime std.fmt.comptimePrint("SIGABRT ({d})", .{@backingInt(posix.SIG.ABRT)}),
            .ILL => comptime std.fmt.comptimePrint("SIGILL ({d})", .{@backingInt(posix.SIG.ILL)}),
            else => "SIGNAL",
        };
    }

    fn raiseSignal(sig: posix.SIG) void {
        if (comptime builtin.target.os.tag == .linux) {
            _ = std.os.linux.tkill(std.os.linux.gettid(), sig);
        } else {
            _ = std.c.raise(sig);
        }
    }

    fn handle(sig: posix.SIG, info: *const posix.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
        // Only print for the test runner itself, not forked children in
        // intentional-fault unit tests such as `pgso_inflate`.
        if (currentPid() == runner_pid and !handling.swap(true, .acq_rel)) {
            writeStderrRaw("ci_test_runner: fatal signal ");
            writeStderrRaw(signalLabel(sig));
            const slot = active_slot.load(.acquire);
            if (slot < 2) {
                writeStderrRaw(slots[slot][0..slot_lens[slot]]);
            } else {
                writeStderrRaw(" outside test\n");
            }
        }

        const dfl: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &dfl, null);

        for (sigs, prev_actions) |each, prev| {
            if (each != sig) continue;
            if ((prev.flags & posix.SA.SIGINFO) != 0) {
                if (prev.handler.sigaction) |prev_fn| {
                    prev_fn(sig, info, ctx);
                }
            }
            break;
        }

        var unblock = posix.sigemptyset();
        posix.sigaddset(&unblock, sig);
        posix.sigprocmask(posix.SIG.UNBLOCK, &unblock, null);
        raiseSignal(sig);
    }
} else struct {
    fn install() void {}
    fn uninstall() void {}
    fn setActive(_: usize, _: usize, _: []const u8) void {}
    fn clearActive() void {}
};

const WatchdogState = struct {
    stop: std.atomic.Value(bool) = .init(false),
    // Monotonic seqlock generation: even = disarmed, odd = armed. Eliminates
    // ABA races when test A disarms and test B re-arms before the watchdog
    // re-checks the armed state.
    generation: std.atomic.Value(u64) = .init(0),
    deadline_ms: std.atomic.Value(i64) = .init(0),
    timeout_s: std.atomic.Value(u64) = .init(0),
    name_ptr: std.atomic.Value(usize) = .init(0),
    name_len: std.atomic.Value(usize) = .init(0),

    fn nowMs(io: Io) i64 {
        const ts = Io.Timestamp.now(io, .awake);
        return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
    }

    fn arm(self: *WatchdogState, io: Io, test_name: []const u8, timeout_s: u64) void {
        const gen = self.generation.load(.monotonic);
        // Release-store metadata so any reader acquire-load that observes a
        // newer test's field synchronizes after the preceding disarm's seq_cst
        // store, forcing the reader's final generation re-check to mismatch.
        self.name_ptr.store(@intFromPtr(test_name.ptr), .release);
        self.name_len.store(test_name.len, .release);
        self.timeout_s.store(timeout_s, .release);
        const budget_ms: i64 = @intCast(@min(timeout_s, std.math.maxInt(i64) / 1000) * 1000);
        self.deadline_ms.store(nowMs(io) +| budget_ms, .release);
        self.generation.store(gen + 1, .seq_cst);
    }

    fn disarm(self: *WatchdogState) void {
        const gen = self.generation.load(.monotonic);
        self.generation.store(gen + 1, .seq_cst);
    }

    fn run(self: *WatchdogState, io: Io) void {
        while (!self.stop.load(.acquire)) {
            const gen = self.generation.load(.acquire);
            if ((gen & 1) == 1) {
                // Acquire-load each metadata field before the seq_cst generation
                // re-check so ARM64/C11 cannot reorder any metadata read past
                // the re-check or observe a torn disarm/re-arm snapshot.
                const deadline = self.deadline_ms.load(.acquire);
                const ptr_int = self.name_ptr.load(.acquire);
                const len = self.name_len.load(.acquire);
                const seconds = self.timeout_s.load(.acquire);
                if (nowMs(io) >= deadline and self.generation.load(.seq_cst) == gen) {
                    var msg_buf: [1024]u8 = undefined;
                    const name: []const u8 = if (ptr_int != 0 and len > 0)
                        @as([*]const u8, @ptrFromInt(ptr_int))[0..@min(len, 768)]
                    else
                        "<unknown>";
                    const msg = std.mem.print(&msg_buf, "\nTIMEOUT ({d}s): {s}\n", .{ seconds, name }) catch "\nTIMEOUT\n";
                    // Dropped on purpose: stderr write failure cannot be reported right before timeout exit 124 (RULES R3.1).
                    Io.File.stderr().writeStreamingAll(io, msg) catch {};
                    std.process.exit(124);
                }
            }
            // Dropped on purpose: a failed or canceled sleep rechecks `stop` and the clock (RULES R3.1).
            io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
    }
};

fn shouldRun(
    test_name: []const u8,
    filters: []const []const u8,
    excludes: *const std.StringHashMap(void),
) bool {
    if (excludes.contains(test_name)) return false;
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.find(u8, test_name, filter) != null) return true;
    }
    return false;
}

fn checkTmuxEnv(alloc: std.mem.Allocator, environ: std.process.Environ) bool {
    var map = environ.createMap(alloc) catch return false;
    defer map.deinit();
    if (map.contains("TMUX")) return false;
    if (map.contains("TMUX_PANE")) return false;
    const raw = map.get("TMUX_TMPDIR") orelse return false;
    return std.mem.eql(u8, raw, ".zig-cache");
}

fn appendResultLine(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    status: []const u8,
    test_name: []const u8,
) void {
    buf.appendSlice(alloc, status) catch return;
    buf.append(alloc, '\t') catch return;
    buf.appendSlice(alloc, test_name) catch return;
    buf.append(alloc, '\n') catch return;
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const args = init.args.toSlice(alloc) catch |err| {
        std.debug.print("ci_test_runner: failed to read arguments: {t}\n", .{err});
        std.process.exit(2);
    };

    var filter_file: ?[]const u8 = null;
    var exclude_file: ?[]const u8 = null;
    var results_file: ?[]const u8 = null;
    var list_tests = false;
    var allow_tmux = false;
    var timeout_s: u64 = 600;
    var filters: std.ArrayList([]const u8) = .empty;
    var excludes = std.StringHashMap(void).init(alloc);

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--list-tests")) {
            list_tests = true;
        } else if (std.mem.eql(u8, arg, "--allow-tmux")) {
            allow_tmux = true;
        } else if (std.mem.eql(u8, arg, "--filter-file")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --filter-file requires a path\n", .{});
                std.process.exit(2);
            }
            filter_file = args[index];
        } else if (std.mem.startsWith(u8, arg, "--filter-file=")) {
            filter_file = arg["--filter-file=".len..];
        } else if (std.mem.eql(u8, arg, "--exclude-file")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --exclude-file requires a path\n", .{});
                std.process.exit(2);
            }
            exclude_file = args[index];
        } else if (std.mem.startsWith(u8, arg, "--exclude-file=")) {
            exclude_file = arg["--exclude-file=".len..];
        } else if (std.mem.eql(u8, arg, "--test-filter")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --test-filter requires a substring\n", .{});
                std.process.exit(2);
            }
            filters.append(alloc, args[index]) catch std.process.exit(2);
        } else if (std.mem.startsWith(u8, arg, "--test-filter=")) {
            filters.append(alloc, arg["--test-filter=".len..]) catch std.process.exit(2);
        } else if (std.mem.eql(u8, arg, "--test-timeout")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --test-timeout requires seconds\n", .{});
                std.process.exit(2);
            }
            timeout_s = std.fmt.parseUnsigned(u64, args[index], 10) catch {
                std.debug.print("ci_test_runner: invalid --test-timeout: {s}\n", .{args[index]});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--test-timeout=")) {
            timeout_s = std.fmt.parseUnsigned(u64, arg["--test-timeout=".len..], 10) catch {
                std.debug.print("ci_test_runner: invalid --test-timeout: {s}\n", .{arg});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, arg, "--results-file")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --results-file requires a path\n", .{});
                std.process.exit(2);
            }
            results_file = args[index];
        } else if (std.mem.startsWith(u8, arg, "--results-file=")) {
            results_file = arg["--results-file=".len..];
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch {
                std.debug.print("ci_test_runner: invalid --seed: {s}\n", .{arg});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, arg, "--seed")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("ci_test_runner: --seed requires a u32\n", .{});
                std.process.exit(2);
            }
            testing.random_seed = std.fmt.parseUnsigned(u32, args[index], 0) catch {
                std.debug.print("ci_test_runner: invalid --seed: {s}\n", .{args[index]});
                std.process.exit(2);
            };
        } else {
            std.debug.print("ci_test_runner: unrecognized argument: {s}\n", .{arg});
            std.process.exit(2);
        }
    }

    if (filter_file) |path| {
        const contents = Io.Dir.cwd().readFileAlloc(runner_threaded_io, path, alloc, .limited(8 * 1024 * 1024)) catch |err| {
            std.debug.print("ci_test_runner: failed to read --filter-file {s}: {t}\n", .{ path, err });
            std.process.exit(2);
        };
        var saw_any = false;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |raw_line| {
            const trimmed = std.mem.trimEnd(u8, raw_line, "\r");
            if (trimmed.len == 0) continue;
            saw_any = true;
            filters.append(alloc, trimmed) catch std.process.exit(2);
        }
        if (!saw_any) {
            std.debug.print("ci_test_runner: --filter-file {s} is empty\n", .{path});
            std.process.exit(2);
        }
    }

    if (exclude_file) |path| {
        const contents = Io.Dir.cwd().readFileAlloc(runner_threaded_io, path, alloc, .limited(8 * 1024 * 1024)) catch |err| {
            std.debug.print("ci_test_runner: failed to read --exclude-file {s}: {t}\n", .{ path, err });
            std.process.exit(2);
        };
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |raw_line| {
            const trimmed = std.mem.trimEnd(u8, raw_line, "\r");
            if (trimmed.len == 0) continue;
            excludes.put(trimmed, {}) catch std.process.exit(2);
        }
    }

    if (list_tests) {
        var out_buf: std.ArrayList(u8) = .empty;
        var matched_count: usize = 0;
        for (builtin.test_functions) |test_fn| {
            if (!shouldRun(test_fn.name, filters.items, &excludes)) continue;
            matched_count += 1;
            out_buf.appendSlice(alloc, test_fn.name) catch std.process.exit(2);
            out_buf.append(alloc, '\n') catch std.process.exit(2);
        }
        if (filters.items.len > 0 and matched_count == 0) {
            std.debug.print("ci_test_runner: filters matched 0 tests\n", .{});
            std.process.exit(2);
        }
        Io.File.stdout().writeStreamingAll(runner_threaded_io, out_buf.items) catch |err| {
            std.debug.print("ci_test_runner: failed to write test list: {t}\n", .{err});
            std.process.exit(2);
        };
        return;
    }

    if (!allow_tmux and !checkTmuxEnv(alloc, init.environ)) {
        std.debug.print("ci_test_runner: unsafe tmux environment (unset TMUX and TMUX_PANE, set TMUX_TMPDIR=.zig-cache)\n", .{});
        std.process.exit(2);
    }

    var watchdog_state: WatchdogState = .{};
    var watchdog_threaded: ?Io.Threaded = null;
    var watchdog_future: ?Io.Future(void) = null;
    if (timeout_s > 0) {
        watchdog_threaded = .init(std.heap.page_allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        const wio = watchdog_threaded.?.io();
        watchdog_future = wio.concurrent(WatchdogState.run, .{ &watchdog_state, wio }) catch |err| {
            std.debug.print("ci_test_runner: failed to start watchdog: {t}\n", .{err});
            std.process.exit(2);
        };
    }
    defer {
        if (watchdog_future) |*fut| {
            watchdog_state.stop.store(true, .release);
            const wio = watchdog_threaded.?.io();
            fut.cancel(wio);
        }
        if (watchdog_threaded) |*wt| {
            wt.deinit();
        }
    }

    var total_matched: usize = 0;
    for (builtin.test_functions) |test_fn| {
        if (shouldRun(test_fn.name, filters.items, &excludes)) total_matched += 1;
    }

    FatalSignal.install();
    defer FatalSignal.uninstall();

    var results_buf: std.ArrayList(u8) = .empty;
    var matched: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaks: usize = 0;
    var total_log_errors: usize = 0;

    for (builtin.test_functions) |test_fn| {
        if (!shouldRun(test_fn.name, filters.items, &excludes)) continue;
        matched += 1;
        FatalSignal.setActive(matched, total_matched, test_fn.name);

        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        testing.log_level = .warn;
        testing.environ = init.environ;
        log_err_count = 0;

        if (timeout_s > 0) {
            watchdog_state.arm(watchdog_threaded.?.io(), test_fn.name, timeout_s);
        }

        var test_status: []const u8 = "pass";
        if (test_fn.func()) |_| {
            passed += 1;
        } else |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                test_status = "skip";
            },
            else => {
                failed += 1;
                test_status = "fail";
                std.debug.print("FAIL ({t}): {s}\n", .{ err, test_fn.name });
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
            },
        }

        if (timeout_s > 0) {
            watchdog_state.disarm();
        }

        testing.io_instance.deinit();
        const leak_count = testing.allocator_instance.deinit();
        FatalSignal.clearActive();
        if (leak_count != 0) {
            leaks += 1;
            if (std.mem.eql(u8, test_status, "pass")) {
                passed -= 1;
                test_status = "leak";
            }
            std.debug.print("FAIL (leaked {d} allocation(s)): {s}\n", .{ leak_count, test_fn.name });
        }
        if (log_err_count != 0) {
            total_log_errors +|= log_err_count;
            if (std.mem.eql(u8, test_status, "pass")) {
                passed -= 1;
                test_status = "log_err";
            }
            std.debug.print("FAIL ({d} error(s) logged): {s}\n", .{ log_err_count, test_fn.name });
        }
        if (results_file != null) {
            appendResultLine(alloc, &results_buf, test_status, test_fn.name);
        }
    }

    if (results_file) |path| {
        Io.Dir.cwd().writeFile(runner_threaded_io, .{
            .sub_path = path,
            .data = results_buf.items,
        }) catch |err| {
            std.debug.print("ci_test_runner: failed to write --results-file {s}: {t}\n", .{ path, err });
            std.process.exit(2);
        };
    }

    if (filters.items.len > 0 and matched == 0) {
        std.debug.print("ci_test_runner: filters matched 0 tests\n", .{});
        std.process.exit(2);
    }

    std.debug.print(
        "ci_test_runner: matched={d} passed={d} skipped={d} failed={d} leaks={d} log_errors={d}\n",
        .{ matched, passed, skipped, failed, leaks, total_log_errors },
    );

    if (failed != 0 or leaks != 0 or total_log_errors != 0) {
        std.process.exit(1);
    }
}

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *std.testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    @disableInstrumentation();
    if (builtin.fuzz) @panic("ci_test_runner does not run in --fuzz mode");
    if (log_err_count != 0) @panic("error logs detected");

    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }

    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}
