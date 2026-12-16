//! Reads the clipboard off the input loop, for `/paste` and Ctrl+V.
//!
//! osascript can take seconds to export a large image, so `start` returns at
//! once and an `std.Io` task runs the export. The export stops at `timeout`,
//! or when shutdown sets the cancel flag, which kills osascript within one
//! poll (`image_attachments.loadClipboardImageAttachment`). The loop takes
//! the finished read in its fact collection with `take` and attaches the
//! image to the agent that asked (`image_commands.zig`). A read that finds
//! no image ends as its `NoImage` says: `/paste` shows a notice, and for
//! Ctrl+V the loop checks that no secret entry holds the composer or opened
//! since the press, then goes on with the text read alone in a new task
//! (`continueWithText`), whose text it pastes instead. Where fx reads no
//! clipboard images, and for a menu's search, Ctrl+V's read is the text read
//! alone from the start (`startText`). The clipboard may hold a key, so a
//! text read starts only while its `SecretGuard` says no secret entry opened
//! since the press, and its text is zeroed before it is freed. The text read
//! is the host's, through `pbpaste` or `xclip`, which stops at its own 2
//! second limit and does not see the cancel flag, so the process's exit
//! leaves one still running (`leaveForExit`). One read runs at a time: a
//! start is refused until the first read is taken.
//!
//! `tests/tla/clipboard_read/ClipboardRead.tla` models the read, and
//! `tests/tla/drivers/clipboard_read/driver.ts` checks the built fx against it.

const std = @import("std");
const builtin = @import("builtin");
const auth_secret = @import("../auth/secret.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const image_attachments = @import("image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const cond_wait = @import("../shared/cond_wait.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");

const Allocator = std.mem.Allocator;
const CaptureBudget = image_attachments.CaptureBudget;
const ClipboardImageAttachment = image_attachments.ClipboardImageAttachment;

/// How long osascript may run before the read stops it.
pub const default_timeout: std.Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(5) };

/// How a read ended.
pub const Outcome = union(enum) {
    image: ClipboardImageAttachment,
    no_image,
    timed_out,
    /// Any other failure, `error.Cancelled` at shutdown included.
    failed: anyerror,
    /// Ctrl+V's text read found this text, which is not empty.
    text: []u8,
    /// Ctrl+V's text read worked and found no text.
    no_text,
    /// Ctrl+V's text read failed.
    text_failed: anyerror,
    /// Ctrl+V's text read did not start: a secret entry opened since the
    /// press (`SecretGuard`).
    text_refused,

    /// The text may be a key, so it is zeroed before it is freed.
    pub fn deinit(self: *Outcome, alloc: Allocator) void {
        switch (self.*) {
            .image => |*loaded| loaded.deinit(alloc),
            .text => |text| auth_secret.zeroAndFree(alloc, text),
            .no_image, .timed_out, .failed, .no_text, .text_failed, .text_refused => {},
        }
        self.* = undefined;
    }

    /// Whether the outcome is Ctrl+V's text read, which the loop pastes.
    pub fn isText(self: Outcome) bool {
        return switch (self) {
            .text, .no_text, .text_failed, .text_refused => true,
            .image, .no_image, .timed_out, .failed => false,
        };
    }

    fn of(result: anyerror!ClipboardImageAttachment) Outcome {
        const loaded = result catch |err| return switch (err) {
            error.NoClipboardImage => .no_image,
            error.TimedOut => .timed_out,
            else => .{ .failed = err },
        };
        return .{ .image = loaded };
    }

    fn ofText(result: host.ClipboardError!?[]u8, alloc: Allocator) Outcome {
        const read = result catch |err| return .{ .text_failed = err };
        const text = read orelse return .no_text;
        if (text.len == 0) {
            alloc.free(text);
            return .no_text;
        }
        return .{ .text = text };
    }
};

/// What the loop does when a read finds no image: `/paste` and an empty
/// paste show a notice, and Ctrl+V pastes the clipboard text.
pub const NoImage = enum { notice, paste_text };

/// Where Ctrl+V's clipboard text goes: into the composer, or into the search
/// of the menu that held the composer when the person pressed Ctrl+V.
pub const Target = enum { composer, search };

/// What Ctrl+V's text read checks in its task right before it reads, so no
/// read of the clipboard, which may hold a key, starts once a secret entry
/// opened since the press (`RULES.md` R4.8; `ClipboardRead.tla`
/// NoTextReadAfterSecretEntryOpened). `opened` counts the secret entries
/// that have opened, which the loop bumps the moment one opens
/// (`auth_runtime.Runtime.secretEntriesCounter`); `at_press` is its value
/// when the person pressed Ctrl+V.
pub const SecretGuard = struct {
    opened: *const std.atomic.Value(u32),
    at_press: u32,

    /// No secret entry can open: for a host with no sign-in.
    pub const none: SecretGuard = .{ .opened = &never_opened, .at_press = 0 };
    const never_opened: std.atomic.Value(u32) = .init(0);

    fn openedSincePress(self: SecretGuard) bool {
        return self.opened.load(.acquire) != self.at_press;
    }
};

/// A read the loop took. `requester` is the agent that asked, compared by
/// address only and never read, or null once that agent has closed
/// (`Runtime.forget`). `on_no_image` and `target` are what the read was
/// started with, and `read` names it (`Runtime.current_read`).
/// `key_field_opened` says a secret entry opened while the read ran or
/// waited to be taken (`Runtime.noteKeyEntriesOpened`). The caller owns
/// `outcome`.
pub const Finished = struct {
    requester: ?*const anyopaque,
    on_no_image: NoImage,
    target: Target = .composer,
    read: u64 = 0,
    key_field_opened: bool = false,
    outcome: Outcome,
};

/// Exports the clipboard image within a budget. `supported` is false where
/// fx cannot read clipboard images, which makes `start` a silent no-op.
pub const Loader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (?*anyopaque, Allocator, CaptureBudget) anyerror!ClipboardImageAttachment,
    supported: bool = true,
};

/// osascript on macOS. Over SSH the caller asks the terminal for the image
/// instead and never starts this read (`image_commands.ctrlVAsksTerminalForImage`).
pub const system_loader: Loader = .{
    .load = loadSystemClipboard,
    .supported = builtin.target.os.tag == .macos,
};

fn loadSystemClipboard(_: ?*anyopaque, alloc: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
    return image_attachments.loadClipboardImageAttachment(alloc, budget);
}

pub const Start = enum { started, busy, unsupported };

const Phase = enum { idle, reading, done };

/// One per app, on the loop thread. The read's task writes only `phase`
/// and `outcome`, under `mutex`, and reads `cancel`, the counter its `guard`
/// points at, and what the start set before the task began: `loader`,
/// `text_reader`, `text_only`, `guard`, and `on_no_image`.
pub const Runtime = struct {
    loader: Loader = system_loader,
    timeout: std.Io.Clock.Duration = default_timeout,
    mutex: std.Io.Mutex = .init,
    phase: Phase = .idle,
    /// Signaled under `mutex` when the read's task finishes (`waitFinished`).
    finished: std.Io.Condition = .init,
    outcome: ?Outcome = null,
    cancel: std.atomic.Value(bool) = .init(false),
    /// The running read's task, which `take` and `deinit` await. Loop
    /// thread only.
    task: ?std.Io.Future(void) = null,
    requester: ?*const anyopaque = null,
    /// Loop thread only.
    on_no_image: NoImage = .notice,
    /// The clipboard Ctrl+V's text read goes through. Set by the start.
    text_reader: host.Clipboard = host.unavailable_clipboard,
    /// Whether the running read skips the image and reads only the text.
    /// Loop thread only.
    text_only: bool = false,
    /// What the text read checks right before it reads. Set by the start.
    guard: SecretGuard = .none,
    /// Loop thread only.
    target: Target = .composer,
    /// Names the running read, or the last one: each start adds one, but
    /// the text read that goes on from an image read keeps its name. Loop
    /// thread only.
    current_read: u64 = 0,
    /// How many secret entries had opened when the loop last said
    /// (`noteKeyEntriesOpened`). Loop thread only.
    key_entries_seen: u32 = 0,
    /// A secret entry opened while this read ran or waited to be taken.
    /// Loop thread only.
    key_field_opened: bool = false,
    /// Tests only: the next task fails to start with this error.
    test_spawn_error: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {},
    /// Tests only: holds the text read's task right before its guard check,
    /// so a test can open a secret entry in that window.
    test_hold_before_text: if (builtin.is_test) ?*TestHold else void = if (builtin.is_test) null else {},

    pub const TestHold = struct {
        reached: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
    };

    /// Starts a read of the clipboard image for `requester` and returns at
    /// once. `.busy` while a read is running or waiting to be taken. A
    /// Ctrl+V read (`.paste_text`) that finds no image ends there: the loop
    /// goes on with `continueWithText`.
    pub fn start(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage) !Start {
        if (comptime builtin.single_threaded) return .unsupported;
        if (!self.loader.supported) return .unsupported;
        return self.startWithin(alloc, requester, on_no_image, .{
            .deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), self.timeout),
        }, .{ .text_reader = host.unavailable_clipboard, .text_only = false, .target = .composer, .guard = .none, .names = .new });
    }

    /// Starts Ctrl+V's text read alone, through `clipboard`, for `target`,
    /// and returns at once: where fx reads no clipboard images, or for a
    /// menu's search, which takes only text. A build with no threads reads
    /// in place instead, so it returns `.unsupported`.
    pub fn startText(self: *Runtime, alloc: Allocator, requester: *const anyopaque, target: Target, clipboard: host.Clipboard, guard: SecretGuard) !Start {
        if (comptime builtin.single_threaded) return .unsupported;
        return self.startWithin(alloc, requester, .paste_text, .{}, .{ .text_reader = clipboard, .text_only = true, .target = target, .guard = guard, .names = .new });
    }

    /// Goes on with Ctrl+V's text read once its image read, which the loop
    /// took, found no image: the text alone, for the composer, under the
    /// same name, so the text lands at the image read's paste mark. The
    /// loop calls it only after it checked that no secret entry holds the
    /// composer or opened since the press; `guard` checks again in the task.
    pub fn continueWithText(self: *Runtime, alloc: Allocator, requester: *const anyopaque, clipboard: host.Clipboard, guard: SecretGuard) !Start {
        if (comptime builtin.single_threaded) return .unsupported;
        return self.startWithin(alloc, requester, .paste_text, .{}, .{ .text_reader = clipboard, .text_only = true, .target = .composer, .guard = guard, .names = .same });
    }

    /// What a start reads besides the image, set only once no read runs.
    const ReadPlan = struct {
        text_reader: host.Clipboard,
        text_only: bool,
        target: Target,
        guard: SecretGuard,
        /// Whether the read takes a new name, or keeps the last read's.
        names: enum { new, same },
    };

    /// Whether a read runs or waits to be taken. Loop thread only.
    pub fn running(self: *const Runtime) bool {
        return self.task != null;
    }

    /// `start` with the budget's deadline and test hook given; the runtime
    /// adds its cancel flag.
    fn startWithin(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage, budget: CaptureBudget, plan: ReadPlan) !Start {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .idle) {
            self.mutex.unlock(io);
            debug_trace.logf("images", "event=clipboard_read_busy", .{});
            return .busy;
        }
        self.phase = .reading;
        self.mutex.unlock(io);

        self.on_no_image = on_no_image;
        self.text_reader = plan.text_reader;
        self.text_only = plan.text_only;
        self.guard = plan.guard;
        var within = budget;
        within.cancel_flag = &self.cancel;
        self.task = self.startTask(alloc, within) catch |err| {
            self.mutex.lockUncancelable(io);
            self.phase = .idle;
            self.mutex.unlock(io);
            self.on_no_image = .notice;
            self.text_only = false;
            self.guard = .none;
            debug_trace.logf("images", "event=clipboard_read_spawn_failed err={s}", .{@errorName(err)});
            return err;
        };
        self.requester = requester;
        self.target = plan.target;
        if (plan.names == .new) self.current_read +%= 1;
        debug_trace.logf("images", "event=clipboard_read_started on_no_image={s} text_only={} target={s}", .{ @tagName(on_no_image), plan.text_only, @tagName(plan.target) });
        return .started;
    }

    /// The export blocks on osascript, so it must run beside the loop, never
    /// inline: `concurrent`, not `async`.
    fn startTask(self: *Runtime, alloc: Allocator, budget: CaptureBudget) !std.Io.Future(void) {
        if (comptime builtin.is_test) {
            if (self.test_spawn_error) |err| return err;
        }
        return io_mod.getIo().concurrent(run, .{ self, alloc, budget });
    }

    fn run(self: *Runtime, alloc: Allocator, budget: CaptureBudget) void {
        const outcome = self.read(alloc, budget);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.outcome = outcome;
        self.phase = .done;
        self.finished.broadcast(io);
    }

    /// The image, or the clipboard text for a text read. The text read
    /// checks its guard last, right before it reads: a secret entry that
    /// opened since the press, even after the loop's own check, stops it
    /// (`ClipboardRead.tla` NoTextReadAfterSecretEntryOpened).
    fn read(self: *Runtime, alloc: Allocator, budget: CaptureBudget) Outcome {
        if (!self.text_only) return Outcome.of(self.loader.load(self.loader.ctx, alloc, budget));
        if (comptime builtin.is_test) {
            if (self.test_hold_before_text) |hold| {
                hold.reached.set(io_mod.getIo());
                hold.release.waitUncancelable(io_mod.getIo());
            }
        }
        if (self.guard.openedSincePress()) {
            debug_trace.logf("images", "event=clipboard_text_read_refused reason=secret_entry_opened", .{});
            return .text_refused;
        }
        return Outcome.ofText(self.text_reader.readText(alloc), alloc);
    }

    /// Waits until no read runs, a started one having finished, or until
    /// `limit` passes, counted from this call. For a test that takes the
    /// read once it is done.
    pub fn waitFinished(self: *Runtime, limit: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const NotReading = struct {
            runtime: *const Runtime,
            pub fn done(ready: @This()) bool {
                return ready.runtime.phase != .reading;
            }
        };
        if (!try cond_wait.waitUntil(io, &self.finished, &self.mutex, limit, NotReading{ .runtime = self })) return error.Timeout;
    }

    /// The finished read, once; null while one runs or none was started.
    pub fn take(self: *Runtime) ?Finished {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .done) {
            self.mutex.unlock(io);
            return null;
        }
        const outcome = self.outcome.?;
        self.outcome = null;
        self.mutex.unlock(io);
        // The task set `.done` last, under the mutex, so it is returning.
        if (self.task) |*task| {
            const finished_wait = input_loop_guard.beginFinishedWait(self.readDone());
            task.await(io);
            finished_wait.end();
        }
        self.task = null;
        self.mutex.lockUncancelable(io);
        self.phase = .idle;
        self.mutex.unlock(io);
        const requester = self.requester;
        self.requester = null;
        const on_no_image = self.on_no_image;
        self.on_no_image = .notice;
        const target = self.target;
        self.target = .composer;
        self.text_only = false;
        self.guard = .none;
        const key_field_opened = self.key_field_opened;
        self.key_field_opened = false;
        debug_trace.logf("images", "event=clipboard_read_taken outcome={s} requester={s} on_no_image={s} key_field_opened={}", .{
            @tagName(outcome),
            if (requester == null) "closed" else "open",
            @tagName(on_no_image),
            key_field_opened,
        });
        return .{ .requester = requester, .on_no_image = on_no_image, .target = target, .read = self.current_read, .key_field_opened = key_field_opened, .outcome = outcome };
    }

    /// The loop says how many key fields have opened so far
    /// (`auth_runtime.Runtime.secretEntriesOpened`) before it starts a read
    /// and before it takes one. When one opened since it last said, the read
    /// still running or waiting to be taken is marked, and it writes nothing
    /// to the composer: the clipboard may hold the key the person copied for
    /// that field, even once it has closed (`ClipboardRead.tla`
    /// NoWriteAfterKeyFieldOpened). The count is compared, not watched, so a
    /// field that opened and closed within one read of input still counts.
    pub fn noteKeyEntriesOpened(self: *Runtime, opened: u32) void {
        if (opened == self.key_entries_seen) return;
        self.key_entries_seen = opened;
        if (self.task == null or self.key_field_opened) return;
        self.key_field_opened = true;
        debug_trace.logf("images", "event=clipboard_read_marked reason=key_field_opened", .{});
    }

    /// Whether the read's task has set `.done`, its last step.
    fn readDone(self: *Runtime) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.phase == .done;
    }

    /// `agent` is closing: a read it started finishes without it, so a new
    /// agent at the same address never takes its image.
    pub fn forget(self: *Runtime, agent: *const anyopaque) void {
        if (self.requester != agent) return;
        self.requester = null;
        debug_trace.logf("images", "event=clipboard_read_requester_closed", .{});
    }

    /// The process's exit: sets the cancel flag, which kills osascript at its
    /// next poll, and waits for the read until `deadline_ms` on the awake
    /// clock. A read that ended is freed as `deinit` frees it. The host's
    /// text read does not see the flag and runs to its own 2 second limit,
    /// past the exit's deadline, so one still running then is left: the
    /// exit stops its child with every other (`process_group.stopEvery`),
    /// and the app its task writes to lives until the process ends
    /// (`ClipboardRead.tla` ExitLeavesText, ShutdownNeverWaitsForDeadline).
    pub fn leaveForExit(self: *Runtime, alloc: Allocator, deadline_ms: i64) void {
        if (self.task == null) return;
        self.cancel.store(true, .seq_cst);
        const wait_ms = @max(deadline_ms - io_mod.awakeMilliTimestamp(), 0);
        self.waitFinished(.{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(wait_ms) } }) catch |err| {
            debug_trace.logf("images", "event=clipboard_read_left reason=exit text_only={} wait_end={s}", .{ self.text_only, @errorName(err) });
            return;
        };
        self.deinit(alloc);
    }

    /// Stops a read in flight and awaits its task, which kills osascript at
    /// its next poll. The host's text read does not see the cancel flag, so
    /// this waits for it up to its own 2 second limit; the process's exit
    /// calls `leaveForExit` instead. A finished read nobody took is freed and
    /// logged as dropped.
    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.cancel.store(true, .seq_cst);
        if (self.task) |*task| task.await(io_mod.getIo());
        if (self.outcome) |*outcome| {
            debug_trace.logf("images", "event=clipboard_read_dropped reason=shutdown outcome={s}", .{switch (outcome.*) {
                .failed, .text_failed => |err| @errorName(err),
                else => @tagName(outcome.*),
            }});
            outcome.deinit(alloc);
        }
        const loader = self.loader;
        const timeout = self.timeout;
        const current_read = self.current_read;
        self.* = .{ .loader = loader, .timeout = timeout, .current_read = current_read };
    }
};

// Tests. The loaders below stand in for osascript: no test reads the real
// clipboard.

/// Blocks until released or cancelled, then ends as `verdict` says.
const ScriptedLoader = struct {
    entered: std.atomic.Value(u32) = .init(0),
    /// Set as the read first enters the loader (`waitEntered`).
    entered_once: std.Io.Event = .unset,
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(u32) = .init(0),
    verdict: std.atomic.Value(u8) = .init(@backingInt(Verdict.no_image)),
    /// Bounds a test that forgets to release the loader.
    max_wait_ms: u32 = 10_000,

    const Verdict = enum(u8) { no_image, timed_out, failed };

    fn loader(self: *ScriptedLoader) Loader {
        return .{ .ctx = self, .load = load };
    }

    fn finish(self: *ScriptedLoader, verdict: Verdict) void {
        self.verdict.store(@backingInt(verdict), .seq_cst);
        self.release.store(true, .seq_cst);
    }

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *ScriptedLoader = @ptrCast(@alignCast(ctx.?));
        _ = self.entered.fetchAdd(1, .seq_cst);
        self.entered_once.set(io_mod.getIo());
        var waited_ms: u32 = 0;
        while (!self.release.load(.seq_cst)) : (waited_ms += 1) {
            budget.check() catch |err| {
                if (err == error.Cancelled) _ = self.cancelled.fetchAdd(1, .seq_cst);
                return err;
            };
            if (waited_ms >= self.max_wait_ms) return error.TestLoaderNotReleased;
            io_mod.sleep(std.time.ns_per_ms);
        }
        self.release.store(false, .seq_cst);
        return switch (@as(Verdict, @fromBackingInt(self.verdict.load(.seq_cst)))) {
            .no_image => error.NoClipboardImage,
            .timed_out => error.TimedOut,
            .failed => error.TestLoaderFailed,
        };
    }
};

/// A read of the image alone, as `/paste` starts.
const image_only: Runtime.ReadPlan = .{ .text_reader = host.unavailable_clipboard, .text_only = false, .target = .composer, .guard = .none, .names = .new };

/// How long a test here waits for the read or its loader to reach a state.
const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

fn waitEntered(loader: *ScriptedLoader) !void {
    loader.entered_once.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.ReadNeverEnteredTheLoader;
}

/// Waits on the runtime's own signal for the read to finish, then takes it.
fn waitTake(runtime: *Runtime) !Finished {
    runtime.waitFinished(test_wait_limit) catch return error.ReadNeverFinished;
    return runtime.take() orelse error.ReadNeverStarted;
}

const agent_a: u8 = 'a';
const agent_b: u8 = 'b';

test "a wait for the read to finish counts its limit from the call, not from each wake" {
    // A read that never finishes, and a waker that wakes the wait each time
    // it waits again without finishing it. A limit counted from each wake
    // would not run out while the wakes come.
    var runtime: Runtime = .{ .phase = .reading };
    defer runtime.phase = .idle;
    var waker: cond_wait.TestWaker = .{ .condition = &runtime.finished, .mutex = &runtime.mutex };
    try waker.start();
    defer waker.finish();
    try std.testing.expectError(error.Timeout, runtime.waitFinished(.{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(200) } }));
    try std.testing.expect(waker.wakes.load(.seq_cst) > 0);
    try std.testing.expect(!waker.gave_up.load(.seq_cst));
}

test "a clipboard read returns at once while the export blocks, refuses a second start, and is taken once with what it was started for" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try waitEntered(&scripted);
    // The export is still blocked: nothing to take, and a second paste is refused.
    try std.testing.expect(runtime.take() == null);
    try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
    try std.testing.expectEqual(@as(u32, 1), scripted.entered.load(.seq_cst));

    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.outcome == .no_image);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_a), finished.requester);
    try std.testing.expectEqual(NoImage.notice, finished.on_no_image);
    try std.testing.expect(runtime.take() == null);
    try std.testing.expect(runtime.task == null);

    // Taken, so the next paste reads again, here for Ctrl+V.
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_b, .paste_text));
    scripted.finish(.timed_out);
    var second = try waitTake(&runtime);
    defer second.outcome.deinit(std.testing.allocator);
    try std.testing.expect(second.outcome == .timed_out);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_b), second.requester);
    try std.testing.expectEqual(NoImage.paste_text, second.on_no_image);

    // A refused start does not change what the running read was started for.
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .paste_text));
    try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
    scripted.finish(.no_image);
    var third = try waitTake(&runtime);
    defer third.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(NoImage.paste_text, third.on_no_image);
}

test "taking a finished read on the input loop awaits its task as a finished wait, which the guard does not report" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    scripted.finish(.no_image);
    // Off the input loop: this wait is the test's own.
    runtime.waitFinished(test_wait_limit) catch return error.ReadNeverFinished;

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const taken = runtime.take();
    input_loop_guard.leave();
    var finished = taken orelse return error.ReadNeverStarted;
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.outcome == .no_image);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "shutdown cancels a blocked clipboard read and joins its worker" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try waitEntered(&scripted);

    runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), scripted.cancelled.load(.seq_cst));
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.outcome == null);
    try std.testing.expect(!runtime.cancel.load(.seq_cst));
}

test "a finished clipboard image nobody took is freed at shutdown" {
    const ImageLoader = struct {
        fn load(_: ?*anyopaque, alloc: Allocator, _: CaptureBudget) anyerror!ClipboardImageAttachment {
            const dir = try image_attachments.createTempSnapshotDir(alloc);
            errdefer alloc.free(dir);
            const path = try std.Io.Dir.path.join(alloc, &.{ dir, "clipboard.png" });
            errdefer alloc.free(path);
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nimage" });
            return .{
                .attachment = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") },
                .source_dir = dir,
            };
        }
    };
    var runtime: Runtime = .{ .loader = .{ .load = ImageLoader.load } };
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    runtime.waitFinished(test_wait_limit) catch return error.ReadNeverFinished;
    const dir = try std.testing.allocator.dupe(u8, runtime.outcome.?.image.source_dir);
    defer std.testing.allocator.free(dir);

    // The testing allocator reports a leak if deinit drops the image.
    runtime.deinit(std.testing.allocator);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, dir, .{}));
}

/// A clipboard whose text read blocks until released, as a hung `pbpaste`
/// or `xclip -o` does, and does not see the cancel flag.
const HeldTextClipboard = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    text: []const u8 = "late words",

    fn clipboard(self: *HeldTextClipboard) host.Clipboard {
        return .{ .context = self, .copy_fn = FakeTextClipboard.copyNothing, .read_text_fn = readText };
    }

    fn readText(context: ?*anyopaque, alloc: Allocator) host.ClipboardError!?[]u8 {
        const self: *HeldTextClipboard = @ptrCast(@alignCast(context.?));
        self.entered.set(io_mod.getIo());
        self.release.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.ReadTimedOut;
        return try alloc.dupe(u8, self.text);
    }
};

/// How long after the call a test gives the exit's wait.
const test_exit_wait_ms = 100;

test "the exit leaves a text read that does not see the cancel flag once its deadline passes" {
    var held: HeldTextClipboard = .{};
    var runtime: Runtime = .{ .loader = .{ .load = ScriptedLoader.load, .supported = false } };
    // The left task still writes its text, so the runtime outlives it, as
    // the app outlives the exit (`main.zig` `runInteractiveToExit`).
    defer runtime.deinit(std.testing.allocator);
    defer held.release.set(io_mod.getIo());

    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, held.clipboard(), .none));
    held.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.ReadNeverEnteredTheReader;

    const deadline_ms = io_mod.awakeMilliTimestamp() + test_exit_wait_ms;
    runtime.leaveForExit(std.testing.allocator, deadline_ms);
    try std.testing.expect(io_mod.awakeMilliTimestamp() >= deadline_ms);
    try std.testing.expect(runtime.running());
    try std.testing.expect(runtime.phase == .reading);
}

test "the exit stops osascript through the cancel flag and frees the read well before its deadline" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try waitEntered(&scripted);

    // A deadline the loader's own wait never reaches: only the cancel flag
    // ends this read.
    runtime.leaveForExit(std.testing.allocator, io_mod.awakeMilliTimestamp() + 60 * std.time.ms_per_s);
    try std.testing.expectEqual(@as(u32, 1), scripted.cancelled.load(.seq_cst));
    try std.testing.expect(!runtime.running());
    try std.testing.expect(runtime.outcome == null);
}

test "the exit frees a finished text read nobody took" {
    var text: FakeTextClipboard = .{ .text = "sk-copied-key" };
    var runtime: Runtime = .{ .loader = .{ .load = ScriptedLoader.load, .supported = false } };
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, text.clipboard(), .none));
    runtime.waitFinished(test_wait_limit) catch return error.ReadNeverFinished;

    // The testing allocator reports a leak if the exit drops the text.
    runtime.leaveForExit(std.testing.allocator, io_mod.awakeMilliTimestamp());
    try std.testing.expect(!runtime.running());
    try std.testing.expect(runtime.outcome == null);
}

test "the exit with no read running returns at once" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    runtime.leaveForExit(std.testing.allocator, io_mod.awakeMilliTimestamp() + 60 * std.time.ms_per_s);
    try std.testing.expect(!runtime.running());
}

test "a clipboard read started by an agent that closed is taken without it" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    runtime.forget(&agent_b);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_a), runtime.requester);
    runtime.forget(&agent_a);
    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.requester == null);
}

test "a failed worker spawn leaves no read running and the next paste starts one" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader(), .test_spawn_error = error.SystemResources };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectError(error.SystemResources, runtime.start(std.testing.allocator, &agent_a, .notice));
    try std.testing.expect(runtime.phase == .idle);
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.requester == null);
    try std.testing.expect(runtime.take() == null);

    runtime.test_spawn_error = null;
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.outcome == .no_image);
}

/// A clipboard whose text read returns `text`, `null` when it is null, or
/// `fails` as an error, and counts its reads.
const FakeTextClipboard = struct {
    text: ?[]const u8 = null,
    fails: bool = false,
    reads: std.atomic.Value(u32) = .init(0),

    fn clipboard(self: *FakeTextClipboard) host.Clipboard {
        return .{ .context = self, .copy_fn = copyNothing, .read_text_fn = readText };
    }

    fn copyNothing(_: ?*anyopaque, _: []const u8) host.ClipboardError!bool {
        return false;
    }

    fn readText(context: ?*anyopaque, alloc: Allocator) host.ClipboardError!?[]u8 {
        const self: *FakeTextClipboard = @ptrCast(@alignCast(context.?));
        _ = self.reads.fetchAdd(1, .seq_cst);
        if (self.fails) return error.ReadFailed;
        const text = self.text orelse return null;
        return try alloc.dupe(u8, text);
    }
};

test "Ctrl+V's image read with no image ends there, and the text read the loop goes on with keeps its name" {
    var scripted: ScriptedLoader = .{};
    var text: FakeTextClipboard = .{ .text = "clipboard words" };
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .paste_text));
    const read = runtime.current_read;
    scripted.finish(.no_image);
    var image = try waitTake(&runtime);
    defer image.outcome.deinit(std.testing.allocator);
    // The task read no text: the loop checks the secret entries first.
    try std.testing.expect(image.outcome == .no_image);
    try std.testing.expectEqual(NoImage.paste_text, image.on_no_image);
    try std.testing.expectEqual(@as(u32, 0), text.reads.load(.seq_cst));

    try std.testing.expectEqual(Start.started, try runtime.continueWithText(std.testing.allocator, &agent_a, text.clipboard(), .none));
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("clipboard words", finished.outcome.text);
    try std.testing.expectEqual(read, finished.read);
    try std.testing.expectEqual(Target.composer, finished.target);
    try std.testing.expectEqual(@as(u32, 1), text.reads.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), scripted.entered.load(.seq_cst));

    // A text read of its own takes a new name.
    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, text.clipboard(), .none));
    var own = try waitTake(&runtime);
    defer own.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(read + 1, own.read);
}

test "a text read does not start once a secret entry opened since the press, even after the loop checked" {
    var text: FakeTextClipboard = .{ .text = "sk-copied-key" };
    var runtime: Runtime = .{ .loader = .{ .load = ScriptedLoader.load, .supported = false } };
    defer runtime.deinit(std.testing.allocator);
    var opened: std.atomic.Value(u32) = .init(7);

    for ([_]bool{ false, true }) |opens_in_window| {
        // The loop checked and started the read; the task stops right
        // before its own check, where a secret entry can still open.
        var hold: Runtime.TestHold = .{};
        runtime.test_hold_before_text = &hold;
        const guard: SecretGuard = .{ .opened = &opened, .at_press = opened.load(.seq_cst) };
        try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, text.clipboard(), guard));
        hold.reached.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.ReadNeverReachedItsCheck;
        if (opens_in_window) _ = opened.fetchAdd(1, .release);
        hold.release.set(io_mod.getIo());
        var finished = try waitTake(&runtime);
        defer finished.outcome.deinit(std.testing.allocator);
        runtime.test_hold_before_text = null;

        if (opens_in_window) {
            try std.testing.expect(finished.outcome == .text_refused);
            try std.testing.expectEqual(@as(u32, 1), text.reads.load(.seq_cst));
        } else {
            try std.testing.expectEqualStrings("sk-copied-key", finished.outcome.text);
            try std.testing.expectEqual(@as(u32, 1), text.reads.load(.seq_cst));
        }
    }
}

test "a text read alone skips the image, keeps its target, and tells an empty clipboard from a failed read" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = .{ .ctx = &scripted, .load = ScriptedLoader.load, .supported = false } };
    defer runtime.deinit(std.testing.allocator);

    var text: FakeTextClipboard = .{ .text = "for the search" };
    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .search, text.clipboard(), .none));
    try std.testing.expect(runtime.running());
    var finished = try waitTake(&runtime);
    try std.testing.expect(!runtime.running());
    try std.testing.expectEqualStrings("for the search", finished.outcome.text);
    try std.testing.expectEqual(Target.search, finished.target);
    finished.outcome.deinit(std.testing.allocator);

    var empty: FakeTextClipboard = .{ .text = "" };
    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, empty.clipboard(), .none));
    var none = try waitTake(&runtime);
    try std.testing.expect(none.outcome == .no_text);
    try std.testing.expectEqual(Target.composer, none.target);
    none.outcome.deinit(std.testing.allocator);

    var broken: FakeTextClipboard = .{ .fails = true };
    try std.testing.expectEqual(Start.started, try runtime.startText(std.testing.allocator, &agent_a, .composer, broken.clipboard(), .none));
    var failed = try waitTake(&runtime);
    try std.testing.expectEqual(@as(anyerror, error.ReadFailed), failed.outcome.text_failed);
    failed.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), scripted.entered.load(.seq_cst));
}

test "a clipboard read is silent where clipboard images are unsupported" {
    var runtime: Runtime = .{ .loader = .{ .load = ScriptedLoader.load, .supported = false } };
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(Start.unsupported, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.take() == null);
}

/// A clock the test moves: each budget check is one tick, and the deadline
/// passes at `deadline_tick`.
const TickClock = struct {
    ticks: std.atomic.Value(u32) = .init(0),
    deadline_tick: u32,

    fn check(ctx: *anyopaque) anyerror!void {
        const self: *TickClock = @ptrCast(@alignCast(ctx));
        const tick = self.ticks.fetchAdd(1, .seq_cst) + 1;
        if (tick >= self.deadline_tick) return error.TimedOut;
    }
};

test "a clipboard read times out at its deadline and not before" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    // A deadline the real clock has reached times out at the first check.
    const passed = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectEqual(Start.started, try runtime.startWithin(std.testing.allocator, &agent_a, .notice, .{ .deadline = passed }, image_only));
    var first = try waitTake(&runtime);
    defer first.outcome.deinit(std.testing.allocator);
    try std.testing.expect(first.outcome == .timed_out);

    // On the test's clock every check before the deadline tick keeps the
    // read waiting, and the check at the deadline tick stops it.
    var clock: TickClock = .{ .deadline_tick = 50 };
    try std.testing.expectEqual(Start.started, try runtime.startWithin(std.testing.allocator, &agent_a, .notice, .{
        .test_hook = .{ .ctx = &clock, .check = TickClock.check },
    }, image_only));
    var second = try waitTake(&runtime);
    defer second.outcome.deinit(std.testing.allocator);
    try std.testing.expect(second.outcome == .timed_out);
    try std.testing.expectEqual(clock.deadline_tick, clock.ticks.load(.seq_cst));
}

test "1000 clipboard reads in a row are each started, finished, and taken once" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    for (0..1000) |index| {
        try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
        try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
        scripted.finish(if (index % 2 == 0) .no_image else .failed);
        var finished = try waitTake(&runtime);
        defer finished.outcome.deinit(std.testing.allocator);
        try std.testing.expect(runtime.take() == null);
    }
    try std.testing.expectEqual(@as(u32, 1000), scripted.entered.load(.seq_cst));
}

/// Plays one sequence of loop steps against a runtime and checks its rules
/// after each: one read at a time, each read taken once with its own
/// outcome, requester, and no-image mode, and nothing left once shut down.
fn playSequence(next: anytype) !void {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    const Expect = enum { idle, reading, done };
    var expect: Expect = .idle;
    var requester: ?*const anyopaque = null;
    var on_no_image: NoImage = .notice;
    var verdict: ScriptedLoader.Verdict = .no_image;
    var steps: usize = 0;
    while (next.step()) |op| : (steps += 1) {
        if (steps >= 64) break;
        switch (op % 5) {
            0 => {
                const who: *const anyopaque = if (next.flag()) &agent_a else &agent_b;
                const asked: NoImage = if (next.flag()) .paste_text else .notice;
                const started = try runtime.start(std.testing.allocator, who, asked);
                if (expect == .idle) {
                    try std.testing.expectEqual(Start.started, started);
                    expect = .reading;
                    requester = who;
                    on_no_image = asked;
                } else try std.testing.expectEqual(Start.busy, started);
            },
            1 => if (expect == .reading) {
                verdict = @fromBackingInt(next.pick(3));
                scripted.finish(verdict);
                expect = .done;
            },
            2 => if (expect == .done) {
                var finished = try waitTake(&runtime);
                defer finished.outcome.deinit(std.testing.allocator);
                try std.testing.expectEqual(requester, finished.requester);
                try std.testing.expectEqual(on_no_image, finished.on_no_image);
                // Ctrl+V's image read with no image ends there: the loop
                // starts its text read (`continueWithText`).
                try std.testing.expectEqualStrings(@tagName(verdict), switch (finished.outcome) {
                    .failed => "failed",
                    else => @tagName(finished.outcome),
                });
                try std.testing.expect(runtime.take() == null);
                expect = .idle;
                requester = null;
            } else try std.testing.expect(runtime.take() == null),
            3 => {
                const who: *const anyopaque = if (next.flag()) &agent_a else &agent_b;
                runtime.forget(who);
                if (requester == who) requester = null;
            },
            else => {
                runtime.deinit(std.testing.allocator);
                try std.testing.expect(runtime.task == null);
                try std.testing.expect(runtime.outcome == null);
                expect = .idle;
                requester = null;
                scripted.release.store(false, .seq_cst);
            },
        }
    }
}

const SmithSteps = struct {
    smith: *std.testing.Smith,

    fn step(self: SmithSteps) ?u8 {
        if (self.smith.eos()) return null;
        return self.smith.value(u8);
    }
    fn flag(self: SmithSteps) bool {
        return self.smith.boolWeighted(1, 1);
    }
    fn pick(self: SmithSteps, n: u8) u8 {
        return self.smith.valueRangeAtMost(u8, 0, n - 1);
    }
};

const RandomSteps = struct {
    random: std.Random,
    left: usize,

    fn step(self: *RandomSteps) ?u8 {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.random.int(u8);
    }
    fn flag(self: *RandomSteps) bool {
        return self.random.boolean();
    }
    fn pick(self: *RandomSteps, n: u8) u8 {
        return self.random.uintLessThan(u8, n);
    }
};

test "clipboard reads keep one read at a time on fuzzed step sequences" {
    const fuzz_seed = @import("fuzz_seed");
    const Read = fuzz_seed.Read;
    const yes: Read = .{ .int = 1 };
    const no: Read = .{ .int = 0 };
    const Seed = struct {
        /// A step: the input goes on, then the step's number. A start then
        /// reads who asks (yes for agent A) and whether text is pasted when
        /// there is no image; a finish reads its verdict only while a read
        /// runs; a forget reads whom (yes for agent A).
        fn step(comptime number: u8) [2]Read {
            return .{ .{ .eos = false }, fuzz_seed.value(u8, number) };
        }
        fn verdict(comptime index: u8) [1]Read {
            return .{fuzz_seed.ranged(u8, index)};
        }
    };
    const seeds = [_][]const u8{
        "",
        // A starts, the read finds no image, a second finish does nothing,
        // B's start is refused, and A takes the outcome.
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(0) ++ Seed.step(1) ++ Seed.step(0) ++ [_]Read{ no, no } ++ Seed.step(2))),
        // A starts, B's start is refused, B is forgotten, A's second start is
        // refused, the read times out, A takes it, and nothing is left.
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, no } ++ Seed.step(0) ++ [_]Read{ no, yes } ++ Seed.step(3) ++ [_]Read{no} ++ Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(1) ++ Seed.step(2) ++ Seed.step(2))),
        // A starts, the read fails, step 5 is a start and is refused, the
        // runtime stops, B starts, and nothing is ready to take yet.
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(2) ++ Seed.step(5) ++ [_]Read{ no, no } ++ Seed.step(4) ++ Seed.step(0) ++ [_]Read{ no, yes } ++ Seed.step(2))),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzClipboardRead, seeds[1..]);
    // The steps each seed plays, in order: a seed that lost or gained a read
    // plays others.
    const plays = [_][]const u8{ &.{ 0, 1, 1, 0, 2 }, &.{ 0, 0, 3, 0, 1, 2, 2 }, &.{ 0, 1, 5, 4, 0, 2 } };
    for (seeds[1..], plays) |seed, play| {
        var smith: std.testing.Smith = .{ .in = seed };
        var played: PlayedSteps = .{ .inner = .{ .smith = &smith } };
        try playSequence(&played);
        try std.testing.expectEqualSlices(u8, play, played.steps[0..played.len]);
    }
    try std.testing.fuzz({}, fuzzClipboardRead, .{ .corpus = &(seeds ++ @import("fuzz_corpus").clipboard_read.*) });
}

/// `SmithSteps` that keeps the step numbers it reads, for the seeds' test.
const PlayedSteps = struct {
    inner: SmithSteps,
    steps: [64]u8 = undefined,
    len: usize = 0,

    fn step(self: *PlayedSteps) ?u8 {
        const number = self.inner.step() orelse return null;
        if (self.len < self.steps.len) {
            self.steps[self.len] = number;
            self.len += 1;
        }
        return number;
    }
    fn flag(self: *PlayedSteps) bool {
        return self.inner.flag();
    }
    fn pick(self: *PlayedSteps, n: u8) u8 {
        return self.inner.pick(n);
    }
};

fn fuzzClipboardRead(_: void, smith: *std.testing.Smith) !void {
    try playSequence(SmithSteps{ .smith = smith });
}

test "clipboard reads keep one read at a time on seeded random step sequences" {
    var prng = std.Random.DefaultPrng.init(0xc11b_0a2d);
    for (0..300) |_| {
        var steps: RandomSteps = .{ .random = prng.random(), .left = 1 + prng.random().uintLessThan(usize, 24) };
        try playSequence(&steps);
    }
}

/// Finishes after a random short delay, so the task stores its outcome at
/// different moments relative to the loop's take and shutdown.
const JitterLoader = struct {
    prng: std.Random.DefaultPrng,
    mutex: std.Io.Mutex = .init,

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *JitterLoader = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(std.testing.io);
        const delay_us = self.prng.random().uintLessThan(u64, 300);
        self.mutex.unlock(std.testing.io);
        io_mod.sleep(delay_us * std.time.ns_per_us);
        try budget.check();
        return error.NoClipboardImage;
    }
};

test "clipboard reads survive the worker finishing at any moment around take and shutdown" {
    var jitter: JitterLoader = .{ .prng = std.Random.DefaultPrng.init(0x7a5e_5eed) };
    var prng = std.Random.DefaultPrng.init(0x0dd5_eed5);
    var taken: usize = 0;
    for (0..500) |_| {
        var runtime: Runtime = .{ .loader = .{ .ctx = &jitter, .load = JitterLoader.load } };
        try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
        io_mod.sleep(prng.random().uintLessThan(u64, 300) * std.time.ns_per_us);
        if (prng.random().boolean()) {
            if (runtime.take()) |finished| {
                var owned = finished;
                owned.outcome.deinit(std.testing.allocator);
                taken += 1;
                try std.testing.expect(runtime.take() == null);
            }
        }
        // Whatever the task has done by now, shutdown awaits it and frees
        // anything left exactly once.
        runtime.deinit(std.testing.allocator);
        try std.testing.expect(runtime.task == null);
        try std.testing.expect(runtime.outcome == null);
    }
    try std.testing.expect(taken <= 500);
}
