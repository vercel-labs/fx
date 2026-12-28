//! Test runner for the nightly fuzz-target coverage binaries
//! (`zig build install-fuzz-coverage -Dcoverage=<folder>`).
//!
//! Runs in normal test mode (never `--fuzz`), so `std.testing.fuzz` replays
//! only the test's saved corpus and an empty smoke input without linking
//! libfuzzer. Accepts `--test-filter <name>` at runtime so one compiled binary
//! can measure each fuzz target in its own short process.
//!
//! Every function here disables coverage instrumentation so the runner itself
//! does not appear in any target's measured source files.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;

pub const std_options: std.Options = .{
    .logFn = log,
};

var log_err_count: usize = 0;
var fba_buffer: [16384]u8 = undefined;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);

fn matchesFilter(test_name: []const u8, filter: []const u8) bool {
    @disableInstrumentation();
    if (std.mem.eql(u8, test_name, filter)) return true;
    if (std.mem.findLast(u8, test_name, ".test.")) |idx| {
        const short = test_name[idx + ".test.".len ..];
        if (std.mem.eql(u8, short, filter)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    const args = init.args.toSlice(fba.allocator()) catch |err| {
        std.debug.print("coverage_test_runner: failed to read arguments: {t}\n", .{err});
        std.process.exit(2);
    };

    var filter: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--test-filter")) {
            index += 1;
            if (index >= args.len) {
                std.debug.print("coverage_test_runner: --test-filter requires a test name\n", .{});
                std.process.exit(2);
            }
            filter = args[index];
        } else if (std.mem.startsWith(u8, arg, "--test-filter=")) {
            filter = arg["--test-filter=".len..];
        } else {
            std.debug.print("coverage_test_runner: unrecognized argument: {s}\n", .{arg});
            std.process.exit(2);
        }
    }

    const wanted = filter orelse {
        std.debug.print("coverage_test_runner: --test-filter <name> is required\n", .{});
        std.process.exit(2);
    };
    if (wanted.len == 0) {
        std.debug.print("coverage_test_runner: --test-filter must not be empty\n", .{});
        std.process.exit(2);
    }

    var matched: usize = 0;
    var fail_count: usize = 0;
    var leaks: usize = 0;

    for (builtin.test_functions) |test_fn| {
        if (!matchesFilter(test_fn.name, wanted)) continue;
        matched += 1;

        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        defer {
            testing.io_instance.deinit();
            if (testing.allocator_instance.deinit() != 0) leaks += 1;
        }
        testing.log_level = .warn;
        testing.environ = init.environ;
        log_err_count = 0;

        if (test_fn.func()) |_| {} else |err| switch (err) {
            error.SkipZigTest => {},
            else => {
                fail_count += 1;
                std.debug.print("FAIL ({t}): {s}\n", .{ err, test_fn.name });
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
            },
        }
        if (log_err_count != 0) {
            fail_count += 1;
            std.debug.print("FAIL ({d} errors logged): {s}\n", .{ log_err_count, test_fn.name });
        }
    }

    if (matched == 0) {
        std.debug.print("coverage_test_runner: no test matched {s}\n", .{wanted});
        std.process.exit(2);
    }
    if (fail_count != 0 or leaks != 0) {
        std.process.exit(1);
    }
}

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *std.testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    @disableInstrumentation();
    if (builtin.fuzz) @panic("coverage_test_runner does not run in --fuzz mode");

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
