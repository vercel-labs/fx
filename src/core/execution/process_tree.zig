const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const child_wait = @import("../shared/child_wait.zig");
const darwin_pidinfo = @import("darwin_pidinfo.zig");
const darwin_process_spawn = @import("../shared/darwin_process_spawn.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const process_identity = @import("process_identity.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const testing_child_signal = @import("../shared/testing_child_signal.zig");

const Allocator = std.mem.Allocator;

const DarwinPipeIdentity = struct {
    handle: u64,
    peer_handle: u64,

    fn eql(self: DarwinPipeIdentity, other: DarwinPipeIdentity) bool {
        return self.handle == other.handle and self.peer_handle == other.peer_handle;
    }
};

/// Kernel-owned command membership that survives environment replacement,
/// exec, process-group changes, and forks. The caller owns `deinit`.
pub const DarwinProcessWitness = struct {
    supervisor_fd: ?std.posix.fd_t,
    child_fd: ?std.posix.fd_t,
    descendant_fd: std.posix.fd_t,
    identity: DarwinPipeIdentity,

    pub fn init() !DarwinProcessWitness {
        if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
        var pipe: [2]std.posix.fd_t = undefined;
        switch (std.posix.errno(std.posix.system.pipe(&pipe))) {
            .SUCCESS => {},
            else => |err| return std.posix.unexpectedErrno(err),
        }
        errdefer closeFd(pipe[0]);
        errdefer closeFd(pipe[1]);
        try setCloseOnExec(pipe[0]);
        try setCloseOnExec(pipe[1]);
        return .{
            .supervisor_fd = pipe[0],
            .child_fd = pipe[1],
            .descendant_fd = darwin_process_spawn.inherited_fd_target(pipe[1]),
            .identity = try captureDarwinPipeIdentity(std.c.getpid(), pipe[1]),
        };
    }

    pub fn childFd(self: DarwinProcessWitness) std.posix.fd_t {
        return self.child_fd orelse unreachable;
    }

    pub fn closeChildCopy(self: *DarwinProcessWitness) void {
        const fd = self.child_fd orelse return;
        closeFd(fd);
        self.child_fd = null;
    }

    pub fn deinit(self: *DarwinProcessWitness) void {
        if (self.child_fd) |fd| closeFd(fd);
        if (self.supervisor_fd) |fd| closeFd(fd);
        self.* = undefined;
    }
};

const Identity = union(enum) {
    linux_start_ticks: u64,
    macos_unique_id: u64,

    fn eql(self: Identity, other: Identity) bool {
        return switch (self) {
            .linux_start_ticks => |ticks| switch (other) {
                .linux_start_ticks => |other_ticks| ticks == other_ticks,
                else => false,
            },
            .macos_unique_id => |unique_id| switch (other) {
                .macos_unique_id => |other_unique_id| unique_id == other_unique_id,
                else => false,
            },
        };
    }
};

const TrackedProcess = struct {
    pid: std.posix.pid_t,
    identity: Identity,
    /// A stop pass stopped this process, and this tracker has not killed or
    /// resumed it since.
    stopped: bool = false,
    /// Already confirmed `.gone`; kept on macOS until the next lineage scan
    /// so its `macos_unique_id` can adopt grandchildren without re-scanning it.
    exited: bool = false,
};

const ProcessSnapshot = struct {
    identity: Identity,
    parent_pid: std.posix.pid_t,
    parent_unique_id: ?u64 = null,
    started_at_us: ?u64 = null,
    /// The process has exited and waits for its parent, or, on Linux, its
    /// parent is reaping it now (`linuxStateHasExited`).
    zombie: bool = false,
    cpu_time: u64 = 0,
};

pub const ActivitySample = struct {
    cpu_time: u64 = 0,
    write_bytes: u64 = 0,
};

pub const ActivityGrowth = struct {
    cpu: bool = false,
    writes: bool = false,
};

/// Minimum CPU growth counted as active activity (10 ms, matching one Linux
/// USER_HZ=100 clock tick so macOS's finer Mach timebase does not report
/// momentary wakeups as sustained CPU work).
const min_cpu_growth_ns: u64 = 10 * std.time.ns_per_ms;

pub fn compareActivity(previous: ActivitySample, current: ActivitySample) ActivityGrowth {
    return .{
        .cpu = current.cpu_time -| previous.cpu_time >= min_cpu_growth_ns,
        .writes = current.write_bytes > previous.write_bytes,
    };
}

pub const DeliverySummary = struct {
    delivered: usize = 0,
    incomplete: bool = false,
};

/// Signal delivery after a command completed naturally. `kept_detached`
/// counts the daemons the latest pass left running.
pub const CompletionDelivery = struct {
    delivery: DeliverySummary = .{},
    kept_detached: usize = 0,
};

const ProcessGroupState = union(enum) {
    found: std.posix.pid_t,
    vanished,
    unavailable,
};

const SessionState = union(enum) {
    found: std.posix.pid_t,
    vanished,
    unavailable,
};

/// How natural completion treats one live tracked process.
const CompletionStanding = enum {
    /// Still in the command's session, so natural completion stops it.
    attached,
    /// Moved to its own session, the POSIX way a program becomes a daemon, so
    /// natural completion leaves it running.
    detached,
    /// Exited or replaced, so nothing remains to stop.
    gone,
};

/// A process whose session cannot be read stays attached, preserving
/// containment when evidence is missing.
fn completionStanding(
    command_session: std.posix.pid_t,
    session: SessionState,
) CompletionStanding {
    return switch (session) {
        .found => |value| if (value == command_session) .attached else .detached,
        .vanished => .gone,
        .unavailable => .attached,
    };
}

const SystemSignalEffects = struct {
    fn capture(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        return captureSnapshot(alloc, pid);
    }

    fn captureLineage(
        alloc: Allocator,
        pid: std.posix.pid_t,
        root_started_at_us: ?u64,
    ) !?ProcessSnapshot {
        if (comptime builtin.target.os.tag == .macos) {
            return captureMacOSLineageSnapshotWith(SystemLibproc, pid, root_started_at_us);
        }
        return try capture(alloc, pid);
    }

    fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
        return inspectProcessGroup(pid);
    }

    fn session(pid: std.posix.pid_t) SessionState {
        return inspectSession(pid);
    }

    fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
        return std.posix.kill(pid, signal);
    }

    fn ownPid() std.posix.pid_t {
        return std.c.getpid();
    }

    fn list(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
        return listProcessIds(alloc, out);
    }

    /// Only macOS has the process table that the lineage scan reads.
    fn lineageScanSupported() bool {
        return builtin.target.os.tag == .macos;
    }

    /// Fills `buffer` with the children of `parent_pid`, as proc_listchildpids
    /// does. Returns its count, which is zero or less when the call fails.
    fn listChildren(parent_pid: std.posix.pid_t, buffer: []std.posix.pid_t) c_int {
        return Darwin.proc_listchildpids(
            parent_pid,
            buffer.ptr,
            @intCast(buffer.len * @sizeOf(std.posix.pid_t)),
        );
    }

    /// Appends the task ids of `parent_pid`. A process that is gone has none.
    fn listTaskIds(
        alloc: Allocator,
        parent_pid: std.posix.pid_t,
        out: *std.ArrayList(std.posix.pid_t),
    ) !void {
        const task_path = try fmt_rt.allocPrint(alloc, "/proc/{d}/task", .{parent_pid});
        defer alloc.free(task_path);
        var task_dir = (try openLinuxProcDir(task_path)) orelse return;
        defer task_dir.close(io_mod.getIo());
        // The directory was just opened, so skip the rewind that `iterate`
        // does first. gVisor fails that lseek with ENOENT once the process
        // has exited, which would abort the whole scan.
        var tasks = task_dir.iterateAssumeFirstIteration();
        while (try tasks.next(io_mod.getIo())) |entry| {
            const tid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
            if (tid <= 0) continue;
            try out.append(alloc, tid);
        }
    }

    /// Appends the children that task `tid` of `parent_pid` lists. A task that
    /// is gone lists none.
    fn listTaskChildren(
        alloc: Allocator,
        parent_pid: std.posix.pid_t,
        tid: std.posix.pid_t,
        out: *std.ArrayList(std.posix.pid_t),
    ) !void {
        const path = try fmt_rt.allocPrint(alloc, "/proc/{d}/task/{d}/children", .{ parent_pid, tid });
        defer alloc.free(path);
        var file = (try openLinuxProcFile(path)) orelse return;
        defer file.close(io_mod.getIo());
        var listed: std.ArrayList(u8) = .empty;
        defer listed.deinit(alloc);
        readLinuxChildrenFile(alloc, file, &listed) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        var children = std.mem.tokenizeAny(u8, listed.items, " \t\r\n");
        while (children.next()) |pid_text| {
            const pid = std.fmt.parseInt(std.posix.pid_t, pid_text, 10) catch continue;
            try out.append(alloc, pid);
        }
    }
};

/// Tracks a command root and descendants across new sessions or process
/// groups. Identity checks guard both traversal and signaling against PID
/// reuse.
pub const Tracker = struct {
    alloc: Allocator,
    root: ?TrackedProcess = null,
    processes: std.ArrayList(TrackedProcess) = .empty,
    macos_child_buffer: []std.posix.pid_t = &.{},
    darwin_process_witness: ?DarwinPipeIdentity = null,
    darwin_process_witness_fd: ?std.posix.fd_t = null,
    macos_root_started_at_us: ?u64 = null,
    last_macos_lineage_scan_ms: ?i64 = null,
    /// True whenever at least one entry became `.gone` since the last full
    /// macOS lineage scan completed, so compaction waits for a post-exit scan.
    macos_exited_unscanned: bool = false,
    /// A scan skipped a process it could not read. The tracker never tracks
    /// it, so no signal reaches it. The mark is for the trace: it does not
    /// change what a signal pass returns.
    scan_incomplete: bool = false,

    pub fn init(alloc: Allocator) !Tracker {
        var tracker = Tracker{ .alloc = alloc };
        errdefer tracker.deinit();
        if (comptime builtin.target.os.tag == .macos) {
            const reported = Darwin.proc_listchildpids(0, null, 0);
            const capacity: usize = if (reported > 0)
                @max(@as(usize, @intCast(reported)) + 256, 1024)
            else
                1024;
            tracker.macos_child_buffer = try alloc.alloc(
                std.posix.pid_t,
                capacity,
            );
        }
        return tracker;
    }

    pub fn deinit(self: *Tracker) void {
        self.processes.deinit(self.alloc);
        if (self.macos_child_buffer.len > 0) {
            self.alloc.free(self.macos_child_buffer);
        }
        self.* = undefined;
    }

    pub fn bindProcessWitness(
        self: *Tracker,
        witness: *const DarwinProcessWitness,
    ) void {
        if (comptime builtin.target.os.tag != .macos) return;
        self.darwin_process_witness = witness.identity;
        self.darwin_process_witness_fd = witness.descendant_fd;
    }

    pub fn refresh(self: *Tracker, root_pid: std.posix.pid_t) !void {
        return self.refreshWith(root_pid, SystemSignalEffects);
    }

    fn refreshWith(
        self: *Tracker,
        root_pid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        const root_snapshot = try self.scanSnapshotWith(root_pid, Effects);
        var traverse_root = false;
        if (root_snapshot) |snapshot| {
            if (self.root) |root| {
                traverse_root = root.pid == root_pid and
                    root.identity.eql(snapshot.identity);
            } else {
                self.root = .{
                    .pid = root_pid,
                    .identity = snapshot.identity,
                };
                self.macos_root_started_at_us = snapshot.started_at_us;
                traverse_root = true;
            }
        }
        if (traverse_root) try self.appendDirectChildrenWith(self.root.?, Effects);
        if (root_snapshot == null) _ = try self.refreshLineageProcessesWith(Effects);

        var parent_index: usize = 0;
        while (parent_index < self.processes.items.len) : (parent_index += 1) {
            const parent = self.processes.items[parent_index];
            if (parent.exited) continue;
            const actual = (self.scanSnapshotWith(parent.pid, Effects) catch continue) orelse continue;
            if (!shouldTraverseParent(parent.identity, actual.identity)) continue;
            try self.appendDirectChildrenWith(parent, Effects);
        }
    }

    pub fn refreshAdditionalRoot(
        self: *Tracker,
        root_pid: std.posix.pid_t,
    ) !void {
        const snapshot = captureSnapshot(self.alloc, root_pid) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try self.appendDirectChildren(.{
            .pid = root_pid,
            .identity = snapshot.identity,
        });
    }

    pub fn refreshLineageProcesses(self: *Tracker) !void {
        _ = try self.refreshLineageProcessesWith(SystemSignalEffects);
    }

    /// Scans all processes on macOS to adopt orphaned descendants. Returns
    /// `true` when the scan completed, or `false` when lineage scanning is
    /// unsupported or `Effects.list` failed with a non-OOM error.
    fn refreshLineageProcessesWith(self: *Tracker, comptime Effects: type) !bool {
        if (!Effects.lineageScanSupported()) return false;
        var pids: std.ArrayList(std.posix.pid_t) = .empty;
        defer pids.deinit(self.alloc);
        Effects.list(self.alloc, &pids) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Without a pid list there is no lineage to find.
            else => return false,
        };
        const own = Effects.ownPid();
        const exited_before = self.exitedCount();
        var changed = true;
        while (changed) {
            changed = false;
            for (pids.items) |pid| {
                if (pid <= 0 or pid == own) continue;
                if (try self.trackLineageProcessWith(pid, Effects)) changed = true;
            }
        }
        self.last_macos_lineage_scan_ms = io_mod.awakeMilliTimestamp();
        // The list covers every exit marked before it, so a completed scan clears
        // the flag. An exit this loop marked came after the list, so the flag stays for the next scan.
        if (self.exitedCount() == exited_before) self.macos_exited_unscanned = false;
        return true;
    }

    fn exitedCount(self: *const Tracker) usize {
        var count: usize = 0;
        for (self.processes.items) |process| {
            if (process.exited) count += 1;
        }
        return count;
    }

    pub fn signalAll(self: *Tracker, signal: std.posix.SIG) usize {
        return self.signalProcessesChecked(signal, null).delivered;
    }

    /// `signalAll`, and whether a tracked process could not be read or
    /// signalled. A caller that must tell "nothing was left to signal" from
    /// "nothing could be signalled" needs both.
    pub fn signalAllChecked(self: *Tracker, signal: std.posix.SIG) DeliverySummary {
        return self.signalProcessesChecked(signal, null);
    }

    /// Stops every tracked process, parents first, for a caller that kills
    /// some of them another way, such as by process group, before this
    /// tracker kills the rest. That kill resumes any stopped process that
    /// neither kill reached.
    pub fn stopAll(self: *Tracker) void {
        self.stopProcessesWith(null, SystemSignalEffects);
    }

    /// Whether `stopUntilNoneNew` ended on a listing that found nothing new,
    /// or after its last round with processes that still started more.
    pub const StopRounds = enum { settled, kept_growing };

    /// How `stopUntilNoneNew` runs, and what its trace lines name.
    pub const StopRoundsOptions = struct {
        /// The scope of its trace lines.
        trace_scope: []const u8,
        /// Names the tree in its trace lines, such as "check 4242".
        subject: []const u8,
        max_rounds: usize = 8,
        /// The longest one round waits for its stops to land.
        land_ms: i64 = 100,
        /// Test builds only: runs with the root's pid right after each
        /// round's stops are sent, and right after each listing after them.
        after_stop: ?*const fn (root: std.posix.pid_t) void = null,
        after_relisting: ?*const fn (root: std.posix.pid_t) void = null,
        /// Test builds only: answers for `processIsStopped`.
        stop_probe: ?*const fn (pid: std.posix.pid_t) anyerror!bool = null,
    };

    /// Stops every tracked process, waits until each stop has landed, and
    /// lists the tree of `root` again, until a listing finds no process it
    /// did not have. kill(2) only queues a SIGSTOP, so a process can start
    /// another after a listing that came before its stop landed, such as a
    /// server in a group of its own; once every listed process has stopped,
    /// a listing that finds nothing new has found everything. Each round
    /// waits at most `land_ms`, and after `max_rounds` the caller kills what
    /// the tracker has.
    pub fn stopUntilNoneNew(self: *Tracker, root: std.posix.pid_t, options: StopRoundsOptions) StopRounds {
        for (0..options.max_rounds) |_| {
            self.stopAll();
            if (options.after_stop) |hook| hook(root);
            const running = self.waitForStops(options.land_ms, options.stop_probe);
            if (running > 0) debug_trace.logfDynamic(options.trace_scope, "{s}: {d} of the processes it started had not stopped after {d} ms; listing them again anyway", .{ options.subject, running, options.land_ms });
            const known = self.processes.items.len;
            self.refresh(root) catch |err| debug_trace.logfDynamic(options.trace_scope, "{s}: could not list the processes it started again err={s}", .{ options.subject, @errorName(err) });
            if (options.after_relisting) |hook| hook(root);
            if (self.processes.items.len == known) return .settled;
        }
        debug_trace.logfDynamic(options.trace_scope, "{s}: what it started still started more after {d} stops; killing what the listings found", .{ options.subject, options.max_rounds });
        return .kept_growing;
    }

    /// Waits, `land_ms` at most, until every tracked process, the root among
    /// them, has stopped, exited, or is gone, and returns how many still ran
    /// when it stopped waiting: 0 once every stop has landed. One whose state
    /// cannot be read counts as running. `stop_probe`, in tests, answers for
    /// `processIsStopped`.
    pub fn waitForStops(
        self: *const Tracker,
        land_ms: i64,
        stop_probe: ?*const fn (pid: std.posix.pid_t) anyerror!bool,
    ) usize {
        const limit = io_mod.milliTimestamp() + land_ms;
        while (true) {
            // `stopAll` stops the root too, and a root whose stop has not
            // landed can still start a process the next listing misses.
            var running: usize = 0;
            if (self.root) |root| running += self.stillRuns(root, stop_probe);
            for (self.processes.items) |process| running += self.stillRuns(process, stop_probe);
            if (running == 0 or io_mod.milliTimestamp() >= limit) return running;
            // Nothing says when a stop lands, so it looks again each
            // millisecond.
            io_mod.sleep(std.time.ns_per_ms);
        }
    }

    /// 1 when `process` has not exited and does not read as stopped, else 0.
    fn stillRuns(
        self: *const Tracker,
        process: TrackedProcess,
        stop_probe: ?*const fn (pid: std.posix.pid_t) anyerror!bool,
    ) usize {
        if (process.exited) return 0;
        const stopped = if (stop_probe) |probe| probe(process.pid) else processIsStopped(self.alloc, process.pid);
        return @intFromBool(!(stopped catch false));
    }

    pub fn signalOutsideProcessGroup(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: std.posix.pid_t,
    ) usize {
        return self.signalProcessesChecked(signal, preserved_group).delivered;
    }

    pub fn signalOutsideProcessGroupChecked(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: std.posix.pid_t,
    ) DeliverySummary {
        return self.signalProcessesChecked(signal, preserved_group);
    }

    fn signalProcessesChecked(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
    ) DeliverySummary {
        return self.signalProcessesWith(
            signal,
            preserved_group,
            SystemSignalEffects,
        );
    }

    /// A SIGKILL stops every tracked process first and kills the same list.
    /// The stops only need to be queued: no listed process can run user code
    /// once its kill lands, so a queued stop is enough for what this pass
    /// does. A process a listed one starts before its stop lands is not on
    /// the list; finding it is the caller's job (`stopUntilNoneNew`).
    fn signalProcessesWith(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) DeliverySummary {
        if (signal != std.posix.SIG.KILL) {
            return self.signalProcessesOnceWith(signal, preserved_group, Effects);
        }
        self.stopProcessesWith(preserved_group, Effects);
        const summary = self.signalProcessesOnceWith(signal, preserved_group, Effects);
        self.resumeStoppedWith(Effects);
        return summary;
    }

    /// Stops every tracked process before a SIGKILL. A parent whose child
    /// dies before its own kill arrives would otherwise run its next command,
    /// as `sleep 30; rm -rf out` does once `sleep` is gone. Parents stop
    /// before their children, because a shell with job control also moves on
    /// when its foreground job stops.
    fn stopProcessesWith(
        self: *Tracker,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) void {
        var summary: DeliverySummary = .{};
        if (self.root) |*root| {
            self.signalTrackedProcessWith(root, std.posix.SIG.STOP, preserved_group, &summary, Effects);
        }
        for (self.processes.items) |*process| {
            self.signalTrackedProcessWith(process, std.posix.SIG.STOP, preserved_group, &summary, Effects);
        }
    }

    /// Sends `signal` to each tracked process, children before parents.
    fn signalProcessesOnceWith(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) DeliverySummary {
        var summary: DeliverySummary = .{};
        var index = self.processes.items.len;
        while (index > 0) {
            index -= 1;
            self.signalTrackedProcessWith(
                &self.processes.items[index],
                signal,
                preserved_group,
                &summary,
                Effects,
            );
        }
        if (self.root) |*root| {
            self.signalTrackedProcessWith(
                root,
                signal,
                preserved_group,
                &summary,
                Effects,
            );
        }
        return summary;
    }

    /// Resumes each process a stop pass stopped that the kill after it
    /// skipped, so a stop never outlasts its kill. A process can leave the
    /// command's session or process group after the stop pass reads it but
    /// before its SIGSTOP lands, and the kill then leaves it alone.
    fn resumeStoppedWith(self: *Tracker, comptime Effects: type) void {
        var summary: DeliverySummary = .{};
        if (self.root) |*root| self.resumeIfStoppedWith(root, &summary, Effects);
        for (self.processes.items) |*process| {
            self.resumeIfStoppedWith(process, &summary, Effects);
        }
    }

    fn resumeIfStoppedWith(
        self: *Tracker,
        process: *TrackedProcess,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) void {
        if (!process.stopped) return;
        process.stopped = false;
        self.signalTrackedProcessWith(process, std.posix.SIG.CONT, null, summary, Effects);
    }

    fn signalTrackedProcessWith(
        self: *Tracker,
        process: *TrackedProcess,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) void {
        if (process.exited) return;
        const actual = Effects.capture(self.alloc, process.pid) catch |err| {
            if (err != error.ProcessNotFound) summary.incomplete = true;
            return;
        };
        if (!process.identity.eql(actual.identity)) return;
        if (actual.zombie) return;
        const process_group = switch (Effects.processGroup(process.pid)) {
            .found => |value| value,
            .vanished => return,
            .unavailable => {
                summary.incomplete = true;
                return;
            },
        };
        if (!shouldSignalProcess(process_group, preserved_group)) return;
        Effects.send(process.pid, signal) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => {
                summary.incomplete = true;
                return;
            },
        };
        summary.delivered += 1;
        if (signal == std.posix.SIG.STOP) process.stopped = true;
        if (signal == std.posix.SIG.KILL) process.stopped = false;
    }

    pub fn anyAlive(self: *Tracker) bool {
        if (self.root) |root| {
            const actual: ?ProcessSnapshot = captureSnapshot(self.alloc, root.pid) catch null;
            if (actual) |snapshot| {
                if (root.identity.eql(snapshot.identity) and snapshotIsAlive(snapshot)) return true;
            }
        }
        for (self.processes.items) |process| {
            if (process.exited) continue;
            const actual = captureSnapshot(self.alloc, process.pid) catch continue;
            if (process.identity.eql(actual.identity) and snapshotIsAlive(actual)) return true;
        }
        return false;
    }

    /// Signals the tracked processes still in `command_session` and leaves
    /// processes that moved to their own session running.
    pub fn signalAttached(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
    ) CompletionDelivery {
        return self.signalAttachedWith(signal, command_session, SystemSignalEffects);
    }

    /// Reports whether any tracked process still in `command_session` is alive.
    pub fn anyAttachedAlive(
        self: *Tracker,
        command_session: std.posix.pid_t,
    ) bool {
        return self.anyAttachedAliveWith(command_session, SystemSignalEffects);
    }

    /// Stops, kills, and resumes the attached processes on a fixed list, as
    /// `signalProcessesWith` does, with the same limit: a process started
    /// before its parent's stop landed is the caller's to find.
    fn signalAttachedWith(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionDelivery {
        if (signal != std.posix.SIG.KILL) {
            return self.signalAttachedOnceWith(signal, command_session, Effects);
        }
        self.stopAttachedWith(command_session, Effects);
        const result = self.signalAttachedOnceWith(signal, command_session, Effects);
        self.resumeStoppedWith(Effects);
        return result;
    }

    /// Stops the attached processes, parents first, for the reasons
    /// `stopProcessesWith` gives.
    fn stopAttachedWith(
        self: *Tracker,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) void {
        var result: CompletionDelivery = .{};
        if (self.root) |*root| {
            self.signalIfAttachedWith(root, std.posix.SIG.STOP, command_session, &result, Effects);
        }
        for (self.processes.items) |*process| {
            self.signalIfAttachedWith(process, std.posix.SIG.STOP, command_session, &result, Effects);
        }
    }

    fn signalAttachedOnceWith(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionDelivery {
        var result: CompletionDelivery = .{};
        var index = self.processes.items.len;
        while (index > 0) {
            index -= 1;
            self.signalIfAttachedWith(
                &self.processes.items[index],
                signal,
                command_session,
                &result,
                Effects,
            );
        }
        if (self.root) |*root| {
            self.signalIfAttachedWith(root, signal, command_session, &result, Effects);
        }
        return result;
    }

    fn signalIfAttachedWith(
        self: *Tracker,
        process: *TrackedProcess,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        result: *CompletionDelivery,
        comptime Effects: type,
    ) void {
        switch (self.completionStandingWith(process.*, command_session, Effects)) {
            .attached => self.signalTrackedProcessWith(
                process,
                signal,
                null,
                &result.delivery,
                Effects,
            ),
            .detached => result.kept_detached += 1,
            .gone => {},
        }
    }

    fn anyAttachedAliveWith(
        self: *Tracker,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) bool {
        if (self.root) |root| {
            if (self.completionStandingWith(root, command_session, Effects) == .attached) return true;
        }
        for (self.processes.items) |process| {
            if (self.completionStandingWith(process, command_session, Effects) == .attached) return true;
        }
        return false;
    }

    fn completionStandingWith(
        self: *Tracker,
        process: TrackedProcess,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionStanding {
        if (process.exited) return .gone;
        const actual = Effects.capture(self.alloc, process.pid) catch |err| switch (err) {
            error.ProcessNotFound => return .gone,
            // An unreadable process stays attached, so cleanup still tries
            // to stop it and reports the failed attempt.
            else => return .attached,
        };
        if (!process.identity.eql(actual.identity) or !snapshotIsAlive(actual)) {
            return .gone;
        }
        return completionStanding(command_session, Effects.session(process.pid));
    }

    fn appendDirectChildren(self: *Tracker, parent: TrackedProcess) !void {
        return self.appendDirectChildrenWith(parent, SystemSignalEffects);
    }

    fn appendDirectChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        switch (builtin.target.os.tag) {
            .linux => try self.appendLinuxChildrenWith(parent, Effects),
            .macos => try self.appendMacOSChildrenWith(parent, Effects),
            else => return error.ProcessTreeUnsupported,
        }
    }

    fn appendLinuxChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        var tids: std.ArrayList(std.posix.pid_t) = .empty;
        defer tids.deinit(self.alloc);
        try Effects.listTaskIds(self.alloc, parent.pid, &tids);
        for (tids.items) |tid| try self.appendLinuxTaskChildrenWith(parent, tid, Effects);
    }

    /// Tracks the children of one task. The parent's identity is checked after
    /// the read and before any child is tracked, so a reused parent adds none.
    fn appendLinuxTaskChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        tid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        var children: std.ArrayList(std.posix.pid_t) = .empty;
        defer children.deinit(self.alloc);
        try Effects.listTaskChildren(self.alloc, parent.pid, tid, &children);
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        for (children.items) |pid| try self.trackChildWith(pid, parent.pid, Effects);
    }

    fn appendMacOSChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        const count = Effects.listChildren(parent.pid, self.macos_child_buffer);
        if (count <= 0) return;
        const child_count = @min(
            @as(usize, @intCast(count)),
            self.macos_child_buffer.len,
        );
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        for (self.macos_child_buffer[0..child_count]) |pid| {
            if (pid > 0) try self.trackChildWith(pid, parent.pid, Effects);
        }
    }

    /// Reads `pid` for a scan. Null means the scan has nothing to track: the
    /// process is gone, or it exists and cannot be read, such as one a
    /// setuid program owns. An unread process has no identity to check, so the
    /// scan skips it and the tracker never signals it.
    fn scanSnapshotWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        comptime Effects: type,
    ) !?ProcessSnapshot {
        return Effects.capture(self.alloc, pid) catch |err| {
            if (err == error.ProcessNotFound) return null;
            if (err == error.ProcessIdentityUnavailable) {
                self.noteUnreadable(pid);
                return null;
            }
            return err;
        };
    }

    fn noteUnreadable(self: *Tracker, pid: std.posix.pid_t) void {
        // One line for each tracker: scans repeat many times a second.
        if (!self.scan_incomplete) {
            debug_trace.logf(
                "process_tree",
                "scan skipped a process it cannot read pid={d}",
                .{pid},
            );
        }
        self.scan_incomplete = true;
    }

    fn parentIdentityMatchesWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !bool {
        const snapshot = (try self.scanSnapshotWith(parent.pid, Effects)) orelse return false;
        return parent.identity.eql(snapshot.identity);
    }

    fn trackChildWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        expected_parent_pid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        const snapshot = (try self.scanSnapshotWith(pid, Effects)) orelse return;
        if (!snapshotBelongsToParent(snapshot, expected_parent_pid)) return;
        if (self.root) |root| {
            if (root.pid == pid and root.identity.eql(snapshot.identity)) return;
        }
        for (self.processes.items) |*process| {
            if (process.pid != pid) continue;
            if (process.identity.eql(snapshot.identity)) {
                process.exited = false;
                return;
            }
            if (process.exited) continue;
            // A macOS entry whose pid was reused died unseen. Its unique id
            // still adopts its children in the next lineage scan, so keep it
            // and track the reused process as a new entry.
            if (std.meta.activeTag(process.identity) == .macos_unique_id) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                continue;
            }
            process.identity = snapshot.identity;
            return;
        }
        try self.processes.append(self.alloc, .{
            .pid = pid,
            .identity = snapshot.identity,
        });
    }

    /// Tracks each live process of `session` that this tracker does not track
    /// yet, except the session's leader and this process. Returns how many it
    /// added. A process whose session or identity cannot be read is never
    /// signalled, and `summary` says it is incomplete.
    fn trackSessionWith(
        self: *Tracker,
        session: std.posix.pid_t,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) !usize {
        var pids: std.ArrayList(std.posix.pid_t) = .empty;
        defer pids.deinit(self.alloc);
        try Effects.list(self.alloc, &pids);
        const own = Effects.ownPid();
        var added: usize = 0;
        next: for (pids.items) |pid| {
            if (pid <= 1 or pid == own or pid == session) continue;
            if (!inSessionWith(pid, session, summary, Effects)) continue;
            const snapshot = Effects.capture(self.alloc, pid) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (err != error.ProcessNotFound) summary.incomplete = true;
                continue;
            };
            // Read after the identity: a process that is alive from this read
            // until its signal is the one this read described, never a later
            // owner of the pid.
            if (!inSessionWith(pid, session, summary, Effects)) continue;
            for (self.processes.items) |*process| {
                if (process.pid != pid) continue;
                if (process.identity.eql(snapshot.identity)) continue :next;
                process.identity = snapshot.identity;
                added += 1;
                continue :next;
            }
            try self.processes.append(self.alloc, .{
                .pid = pid,
                .identity = snapshot.identity,
            });
            added += 1;
        }
        return added;
    }

    fn trackLineageProcessWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        comptime Effects: type,
    ) !bool {
        const snapshot: ProcessSnapshot = if (comptime Effects == SystemSignalEffects)
            (Effects.captureLineage(self.alloc, pid, self.macos_root_started_at_us) catch return false) orelse return false
        else blk: {
            const full = Effects.capture(self.alloc, pid) catch return false;
            if (!couldBelongByStart(
                self.macos_root_started_at_us,
                full.started_at_us,
            )) return false;
            break :blk full;
        };
        const identity = snapshot.identity;
        const parent_unique_id = snapshot.parent_unique_id orelse return false;
        if (!self.containsMacOSUniqueId(parent_unique_id) and
            !try self.processHasBoundWitness(pid))
        {
            return false;
        }
        if (self.root) |root| {
            if (root.pid == pid and root.identity.eql(identity)) return false;
        }
        for (self.processes.items) |*process| {
            if (process.pid != pid) continue;
            if (process.identity.eql(identity)) return false;
            if (process.exited) continue;
            if (std.meta.activeTag(process.identity) == .macos_unique_id) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                continue;
            }
            process.identity = identity;
            return true;
        }
        try self.processes.append(self.alloc, .{
            .pid = pid,
            .identity = identity,
        });
        return true;
    }

    pub fn activeProcessCount(self: *const Tracker) usize {
        var count: usize = 0;
        for (self.processes.items) |process| {
            if (!process.exited) count += 1;
        }
        return count;
    }

    /// Reaps each tracked process that has exited and is a child of this
    /// process, and drops it from the list in the same pass, so no later
    /// signal can name its pid once the kernel frees it. Never reaps the root
    /// or `target_pid`: their exit status belongs to the caller's own wait.
    /// Returns how many it reaped. Only a Linux child subreaper adopts such
    /// children, so elsewhere it reaps nothing.
    pub fn reapExitedChildren(self: *Tracker, target_pid: std.posix.pid_t) usize {
        if (comptime builtin.target.os.tag != .linux) return 0;
        var waiter: child_wait.SystemWaitpid = .{};
        return self.reapExitedChildrenWith(target_pid, &waiter);
    }

    /// `waiter.waitpid(pid, status)` makes one non-blocking call, as
    /// `child_wait.SystemWaitpid` does. Tests pass a fake waiter.
    fn reapExitedChildrenWith(
        self: *Tracker,
        target_pid: std.posix.pid_t,
        waiter: anytype,
    ) usize {
        const root_pid: ?std.posix.pid_t = if (self.root) |root| root.pid else null;
        var reaped: usize = 0;
        var write_index: usize = 0;
        for (self.processes.items) |process| {
            // A pid of 0 or less would ask waitpid for any child in a group,
            // the target too.
            const may_reap = process.pid > 0 and
                process.pid != target_pid and
                process.pid != root_pid;
            if (may_reap) {
                var status: c_int = undefined;
                if (child_wait.pollExit(process.pid, &status, waiter) == .exited) {
                    reaped += 1;
                    continue;
                }
            }
            self.processes.items[write_index] = process;
            write_index += 1;
        }
        self.processes.items.len = write_index;
        return reaped;
    }

    pub const macos_lineage_prune_interval_ms: i64 = 250;

    /// Drops tracked descendants that have exited or whose PID was reused.
    /// Keeps entries that temporarily cannot be read so cleanup still tries to
    /// signal them. On macOS, marks `.gone` entries as exited in one pass and
    /// scans process lineage at most once per `macos_lineage_prune_interval_ms`
    /// before compacting them out so a live grandchild is adopted while its
    /// exited parent's `macos_unique_id` is still in the list. During cooldown
    /// or if the lineage scan fails, keeps all entries this round.
    pub fn pruneExited(self: *Tracker) void {
        if (comptime builtin.target.os.tag == .macos) {
            self.pruneMacOSExitedAt(io_mod.awakeMilliTimestamp(), SystemLineageScan);
            return;
        }
        _ = self.compactTrackedProcesses(false);
    }

    pub const SystemLineageScan = struct {
        pub fn run(tracker: *Tracker) !bool {
            return tracker.refreshLineageProcessesWith(SystemSignalEffects);
        }
    };

    fn macosLineageScanDue(self: *const Tracker, now_ms: i64) bool {
        const last_ms = self.last_macos_lineage_scan_ms orelse return true;
        return now_ms -% last_ms >= macos_lineage_prune_interval_ms;
    }

    pub fn pruneMacOSExitedAt(self: *Tracker, now_ms: i64, comptime LineageScan: type) void {
        var any_exited = false;
        for (self.processes.items) |*process| {
            if (process.exited) {
                any_exited = true;
                continue;
            }
            if (checkTrackedProcessAlive(self.alloc, process.*) == .gone) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                any_exited = true;
            }
        }
        if (!any_exited) return;

        if (!self.macos_exited_unscanned) {
            var write_index: usize = 0;
            for (self.processes.items) |process| {
                if (process.exited) continue;
                self.processes.items[write_index] = process;
                write_index += 1;
            }
            self.processes.items.len = write_index;
            return;
        }

        if (!self.macosLineageScanDue(now_ms)) return;
        const exited_before = self.alloc.alloc(bool, self.processes.items.len) catch return;
        defer self.alloc.free(exited_before);
        for (self.processes.items, exited_before) |process, *was_exited| was_exited.* = process.exited;
        const scanned = LineageScan.run(self) catch return;
        if (!scanned) return;
        self.last_macos_lineage_scan_ms = now_ms;

        // Only entries exited before the scan are dropped: its list covered them.
        // An entry the scan marked stays, and sets the flag so the next prune scans first.
        var marked = false;
        var write_index: usize = 0;
        for (self.processes.items, 0..) |process, index| {
            const was_exited = index < exited_before.len and exited_before[index];
            if (process.exited and !was_exited) marked = true;
            if (was_exited) continue;
            self.processes.items[write_index] = process;
            write_index += 1;
        }
        self.processes.items.len = write_index;
        self.macos_exited_unscanned = marked;
    }

    fn compactTrackedProcesses(
        self: *Tracker,
        comptime sample_activity: bool,
    ) ActivitySample {
        var total: ActivitySample = .{};
        var write_index: usize = 0;
        for (self.processes.items) |process| {
            const result = if (sample_activity)
                sampleTrackedProcessActivity(self.alloc, process)
            else
                checkTrackedProcessAlive(self.alloc, process);
            switch (result) {
                .alive => |sample| {
                    if (sample_activity) {
                        total.cpu_time +|= sample.cpu_time;
                        total.write_bytes +|= sample.write_bytes;
                    }
                    self.processes.items[write_index] = process;
                    write_index += 1;
                },
                .keep_on_error => {
                    self.processes.items[write_index] = process;
                    write_index += 1;
                },
                .gone => {},
            }
        }
        self.processes.items.len = write_index;
        return total;
    }

    /// Samples total CPU time and write bytes across `root_pid` (when
    /// `include_root` is true) and all tracked descendants. Read errors for a
    /// process count as zero activity and never fail the caller.
    pub fn sampleActivity(
        self: *Tracker,
        root_pid: std.posix.pid_t,
        include_root: bool,
    ) ActivitySample {
        if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return .{};
        // Read errors mean a process vanished or denied access; partial tree samples stay valid.
        self.refresh(root_pid) catch {};
        if (comptime builtin.target.os.tag == .macos) {
            // Best-effort witness scan; missing processes count as zero activity.
            self.refreshLineageProcesses() catch {};
        }
        var total: ActivitySample = .{};
        if (include_root) {
            if (self.root) |root| {
                if (root.pid == root_pid) {
                    const sample = sampleProcessActivity(self.alloc, root.pid, root.identity);
                    total.cpu_time +|= sample.cpu_time;
                    total.write_bytes +|= sample.write_bytes;
                }
            }
        }
        const children = self.compactTrackedProcesses(true);
        total.cpu_time +|= children.cpu_time;
        total.write_bytes +|= children.write_bytes;
        return total;
    }

    fn processHasBoundWitness(self: *Tracker, pid: std.posix.pid_t) !bool {
        if (comptime builtin.target.os.tag != .macos) return false;
        const expected = self.darwin_process_witness orelse return false;
        const fd = self.darwin_process_witness_fd orelse return false;
        const actual = captureDarwinPipeIdentity(pid, fd) catch return false;
        return expected.eql(actual);
    }

    fn containsMacOSUniqueId(self: *Tracker, unique_id: u64) bool {
        if (self.root) |root| {
            if (identityHasMacOSUniqueId(root.identity, unique_id)) return true;
        }
        for (self.processes.items) |process| {
            if (identityHasMacOSUniqueId(process.identity, unique_id)) return true;
        }
        return false;
    }
};

/// How many times `endSession` looks for members after a kill: a member can
/// start another process while the kill runs.
const session_end_passes: usize = 16;

/// Kills every live process whose session is `session`, except the session's
/// leader (the process with that pid, which the caller ends or keeps) and
/// this process. A process that left the session with `setsid` is not in it
/// and is not touched. Members are stopped before any is killed, as
/// `Tracker.signalAll` does, and the session is read again after each kill.
///
/// The caller must own `session`: this process leads it, or holds its
/// leader's identity, since the session id only names the session while a
/// member lives, and a leader that is gone leaves nothing to check it by.
/// A session this process belongs to without leading is refused. A process
/// whose session or identity cannot be read is not signalled, and the summary
/// says it is incomplete.
pub fn endSession(alloc: Allocator, session: std.posix.pid_t) !DeliverySummary {
    return endSessionWith(alloc, session, SystemSignalEffects);
}

fn endSessionWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !DeliverySummary {
    var summary: DeliverySummary = .{};
    if (session <= 1) return summary;
    const own = Effects.ownPid();
    if (session != own) switch (Effects.session(own)) {
        .found => |own_session| if (own_session == session) return summary,
        .vanished, .unavailable => {
            summary.incomplete = true;
            return summary;
        },
    };
    var tracker = try Tracker.init(alloc);
    defer tracker.deinit();
    for (0..session_end_passes) |_| {
        if (try tracker.trackSessionWith(session, &summary, Effects) == 0) return summary;
        const pass_summary = tracker.signalProcessesWith(std.posix.SIG.KILL, null, Effects);
        summary.delivered += pass_summary.delivered;
        summary.incomplete = summary.incomplete or pass_summary.incomplete;
    }
    // Every pass found a member, so the last kill may have left new ones.
    summary.incomplete = true;
    return summary;
}

/// Whether no live process but the session's leader and this process belongs
/// to `session`. Once that is true, nothing can join the session: a process
/// enters a session only by being started by a member. A zombie member counts
/// as gone, and a member whose session cannot be read counts as alive. A
/// process list is not a snapshot: a member can start a process that a list
/// already read past and then exit before the list reaches it. So the list is
/// read twice, and both reads must find no member.
pub fn sessionIsEmpty(alloc: Allocator, session: std.posix.pid_t) !bool {
    return sessionIsEmptyWith(alloc, session, SystemSignalEffects);
}

fn sessionIsEmptyWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !bool {
    if (session <= 1) return false;
    for (0..2) |_| {
        if (try sessionHasLiveMemberWith(alloc, session, Effects)) return false;
    }
    return true;
}

fn sessionHasLiveMemberWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !bool {
    var pids: std.ArrayList(std.posix.pid_t) = .empty;
    defer pids.deinit(alloc);
    try Effects.list(alloc, &pids);
    const own = Effects.ownPid();
    for (pids.items) |pid| {
        if (pid <= 1 or pid == own or pid == session) continue;
        switch (Effects.session(pid)) {
            .found => |value| if (value != session) continue,
            .vanished => continue,
            .unavailable => return true,
        }
        const snapshot = Effects.capture(alloc, pid) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.ProcessNotFound) continue;
            return true;
        };
        if (!snapshot.zombie) return true;
    }
    return false;
}

/// Whether `pid` is in `session`. A process whose session cannot be read is
/// not counted in it, since it is never signalled unread, and `summary` says
/// it is incomplete. A process that ended is simply not in it.
fn inSessionWith(
    pid: std.posix.pid_t,
    session: std.posix.pid_t,
    summary: *DeliverySummary,
    comptime Effects: type,
) bool {
    switch (Effects.session(pid)) {
        .found => |value| return value == session,
        .vanished => return false,
        .unavailable => {
            summary.incomplete = true;
            return false;
        },
    }
}

fn identityHasMacOSUniqueId(identity: Identity, unique_id: u64) bool {
    return switch (identity) {
        .macos_unique_id => |actual| actual == unique_id,
        else => false,
    };
}

fn setCloseOnExec(fd: std.posix.fd_t) !void {
    while (true) switch (std.posix.errno(std.posix.system.fcntl(
        fd,
        std.posix.F.SETFD,
        @as(usize, std.posix.FD_CLOEXEC),
    ))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

fn closeFd(fd: std.posix.fd_t) void {
    switch (std.posix.errno(std.posix.system.close(fd))) {
        .SUCCESS, .INTR => {},
        else => {},
    }
}

fn captureDarwinPipeIdentity(
    pid: std.posix.pid_t,
    fd: std.posix.fd_t,
) !DarwinPipeIdentity {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return captureDarwinPipeIdentityWith(darwin_pidinfo.Libc, pid, fd);
}

/// Reads the pipe behind `fd` in `pid`. A zero or negative return reads errno:
/// ESRCH means the process is gone, and any other errno means the pipe cannot
/// be read.
fn captureDarwinPipeIdentityWith(
    comptime Raw: type,
    pid: std.posix.pid_t,
    fd: std.posix.fd_t,
) !DarwinPipeIdentity {
    var info: Darwin.PipeFdInfo = undefined;
    const read = darwin_pidinfo.readFd(Raw, pid, fd, Darwin.proc_pid_fd_pipe_info, std.mem.asBytes(&info));
    if (read.len <= 0) {
        return switch (read.errno) {
            .SRCH => error.ProcessNotFound,
            else => error.ProcessIdentityUnavailable,
        };
    }
    if (read.len != @as(c_int, @sizeOf(Darwin.PipeFdInfo))) {
        return error.ProcessIdentityUnavailable;
    }
    return .{
        .handle = info.pipeinfo.pipe_handle,
        .peer_handle = info.pipeinfo.pipe_peerhandle,
    };
}

fn couldBelongByStart(root_started_at_us: ?u64, candidate_started_at_us: ?u64) bool {
    const root = root_started_at_us orelse return true;
    const candidate = candidate_started_at_us orelse return false;
    return candidate >= root;
}

fn darwinStartTimeUs(seconds: u64, microseconds: u64) u64 {
    const scaled = @mulWithOverflow(seconds, @as(u64, std.time.us_per_s));
    if (scaled[1] != 0) return std.math.maxInt(u64);
    const total = @addWithOverflow(scaled[0], microseconds);
    return if (total[1] == 0) total[0] else std.math.maxInt(u64);
}

fn shouldTraverseParent(expected: Identity, actual: Identity) bool {
    return expected.eql(actual);
}

fn snapshotBelongsToParent(
    snapshot: ProcessSnapshot,
    expected_parent_pid: std.posix.pid_t,
) bool {
    return snapshot.parent_pid == expected_parent_pid;
}

fn shouldSignalProcess(
    process_group: ?std.posix.pid_t,
    preserved_group: ?std.posix.pid_t,
) bool {
    const preserved = preserved_group orelse return true;
    const actual = process_group orelse return false;
    return actual != preserved;
}

fn inspectProcessGroup(pid: std.posix.pid_t) ProcessGroupState {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return .unavailable;
    }
    const process_group = getpgid(pid);
    if (process_group >= 0) return .{ .found = process_group };
    return switch (std.c.errno(process_group)) {
        .SRCH => .vanished,
        else => .unavailable,
    };
}

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;

fn inspectSession(pid: std.posix.pid_t) SessionState {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return .unavailable;
    }
    const session = getsid(pid);
    if (session >= 0) return .{ .found = session };
    return switch (std.c.errno(session)) {
        .SRCH => .vanished,
        else => .unavailable,
    };
}

extern "c" fn getsid(pid: std.posix.pid_t) std.posix.pid_t;

/// Reads a task's whole `children` list into `out`. It is a seq file, and
/// one read returns at most about a page of it, so it reads until the end.
fn readLinuxChildrenFile(alloc: Allocator, file: std.Io.File, out: *std.ArrayList(u8)) !void {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    while (true) {
        try out.ensureUnusedCapacity(alloc, 4096);
        const room = out.unusedCapacitySlice();
        const result = std.posix.system.read(file.handle, room.ptr, room.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => {
                if (result == 0) return;
                out.items.len += @intCast(result);
            },
            .INTR => continue,
            .SRCH, .NOENT => return error.ProcessNotFound,
            else => return error.ProcessTreeInspectionFailed,
        }
    }
}

fn openLinuxProcDir(path: []const u8) !?std.Io.Dir {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    // A process can disappear between identity validation and opening its
    // procfs entry. The POSIX wrapper maps Linux's ESRCH to FileNotFound;
    // std.Io currently treats ESRCH from directory opens as unexpected.
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{ .handle = fd };
}

fn openLinuxProcFile(path: []const u8) !?std.Io.File {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    };
}

/// Appends the pid of every process the OS lists, in no particular order.
/// A process can start or end while the list is read.
fn listProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    switch (builtin.target.os.tag) {
        .linux => try listLinuxProcessIds(alloc, out),
        .macos => try listMacOSProcessIds(alloc, out),
        else => return error.ProcessTreeUnsupported,
    }
}

fn listLinuxProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    var proc_dir = (try openLinuxProcDir("/proc")) orelse
        return error.ProcessTreeInspectionFailed;
    defer proc_dir.close(io_mod.getIo());
    var entries = proc_dir.iterateAssumeFirstIteration();
    while (try entries.next(io_mod.getIo())) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        if (pid > 0) try out.append(alloc, pid);
    }
}

fn listMacOSProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return listMacOSProcessIdsWith(LibcAllPids, alloc, out);
}

/// The libc call behind `listMacOSProcessIds`. A test swaps it for a fake list.
const LibcAllPids = struct {
    fn count(buffer: ?*anyopaque, buffer_size: c_int) c_int {
        return Darwin.proc_listallpids(buffer, buffer_size);
    }
};

fn listMacOSProcessIdsWith(
    comptime Libproc: type,
    alloc: Allocator,
    out: *std.ArrayList(std.posix.pid_t),
) !void {
    const reported = Libproc.count(null, 0);
    if (reported <= 0) return error.ProcessTreeInspectionFailed;
    const buffer = try alloc.alloc(std.posix.pid_t, @as(usize, @intCast(reported)) + 256);
    defer alloc.free(buffer);
    const count = Libproc.count(
        buffer.ptr,
        @intCast(buffer.len * @sizeOf(std.posix.pid_t)),
    );
    if (count <= 0) return error.ProcessTreeInspectionFailed;
    const pids = buffer[0..@min(@as(usize, @intCast(count)), buffer.len)];
    // Reserve the list once, so the appends below never regrow it (R6.3).
    try out.ensureUnusedCapacity(alloc, pids.len);
    for (pids) |pid| {
        if (pid > 0) out.appendAssumeCapacity(pid);
    }
}

fn darwinGroupMemberIsLive(read: darwin_pidinfo.Read, pbi_status: u32) bool {
    if (read.len <= 0) return read.errno != .SRCH;
    if (read.len != @as(c_int, @sizeOf(Darwin.ProcBsdInfo))) return true;
    return pbi_status != Darwin.process_status_zombie;
}

/// Returns how many live (non-zombie) processes currently belong to macOS
/// process group `pgid`, or null when the kernel group query fails.
pub fn darwinProcessGroupLiveMemberCount(pgid: std.posix.pid_t) ?usize {
    if (comptime builtin.target.os.tag != .macos) return null;
    return darwinProcessGroupLiveMemberCountWith(SystemLibproc, pgid);
}

fn darwinProcessGroupLiveMemberCountWith(comptime Libproc: type, pgid: std.posix.pid_t) ?usize {
    if (pgid <= 0) return null;
    var pids: [64]c_int = undefined;
    const bytes = Libproc.listGroupPids(pgid, &pids);
    if (bytes < 0) return null;
    const count: usize = @intCast(@divTrunc(bytes, @sizeOf(c_int)));
    if (count == 0) return 0;
    const filled = @min(count, pids.len);
    var live: usize = 0;
    for (pids[0..filled]) |raw_pid| {
        if (raw_pid <= 0) continue;
        var info: Darwin.ProcBsdInfo = std.mem.zeroes(Darwin.ProcBsdInfo);
        const read = Libproc.pidInfoArg(raw_pid, Darwin.proc_pid_bsd_info, 1, std.mem.asBytes(&info));
        if (darwinGroupMemberIsLive(read, info.pbi_status)) live += 1;
    }
    // `proc_listpids` caps its byte count at the buffer size, so a full buffer
    // can hide live members beyond slot 64 even when all 64 returned slots are dead.
    if (live == 0 and count >= pids.len) return 1;
    return live;
}

test "FXC-2150: darwinGroupMemberIsLive treats EPERM and running as live and ESRCH and zombie as not live" {
    const full: c_int = @sizeOf(Darwin.ProcBsdInfo);
    try std.testing.expect(!darwinGroupMemberIsLive(.{ .len = 0, .errno = .SRCH }, 0));
    try std.testing.expect(!darwinGroupMemberIsLive(.{ .len = -1, .errno = .SRCH }, 0));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = 0, .errno = .SUCCESS }, 0));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = 0, .errno = .PERM }, 0));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = -1, .errno = .PERM }, 0));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = 0, .errno = .NOMEM }, 0));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = full - 1, .errno = .SUCCESS }, Darwin.process_status_zombie));
    try std.testing.expect(!darwinGroupMemberIsLive(.{ .len = full, .errno = .SUCCESS }, Darwin.process_status_zombie));
    try std.testing.expect(darwinGroupMemberIsLive(.{ .len = full, .errno = .SUCCESS }, 2));
}

test "FXC-2260: darwinProcessGroupLiveMemberCount treats full buffer with dead slots as live" {
    const FakeLibproc = struct {
        var list_bytes: c_int = 0;
        var list_pids: [64]c_int = @splat(0);
        var next_read: darwin_pidinfo.Read = .{ .len = 0, .errno = .SRCH };
        var next_status: u32 = 0;

        fn listGroupPids(pgid: std.posix.pid_t, buffer: []c_int) c_int {
            _ = pgid;
            const copy_len = @min(buffer.len, list_pids.len);
            @memcpy(buffer[0..copy_len], list_pids[0..copy_len]);
            return list_bytes;
        }

        fn pidInfoArg(_: std.posix.pid_t, _: c_int, _: u64, buffer: []u8) darwin_pidinfo.Read {
            if (next_read.len == @as(c_int, @sizeOf(Darwin.ProcBsdInfo)) and
                buffer.len >= @sizeOf(Darwin.ProcBsdInfo))
            {
                var info: Darwin.ProcBsdInfo = std.mem.zeroes(Darwin.ProcBsdInfo);
                info.pbi_status = next_status;
                @memcpy(buffer[0..@sizeOf(Darwin.ProcBsdInfo)], std.mem.asBytes(&info));
            }
            return next_read;
        }
    };

    try std.testing.expectEqual(@as(?usize, null), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 0));
    try std.testing.expectEqual(@as(?usize, null), darwinProcessGroupLiveMemberCountWith(FakeLibproc, -42));

    FakeLibproc.list_bytes = -1;
    try std.testing.expectEqual(@as(?usize, null), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));

    FakeLibproc.list_bytes = 0;
    try std.testing.expectEqual(@as(?usize, 0), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));

    for (&FakeLibproc.list_pids, 1..) |*slot, idx| slot.* = @intCast(idx);
    FakeLibproc.list_bytes = 3 * @sizeOf(c_int);
    FakeLibproc.next_read = .{ .len = 0, .errno = .SRCH };
    try std.testing.expectEqual(@as(?usize, 0), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));

    // Full 64-slot buffer with all exited members must still return >= 1.
    FakeLibproc.list_bytes = @intCast(FakeLibproc.list_pids.len * @sizeOf(c_int));
    FakeLibproc.next_read = .{ .len = 0, .errno = .SRCH };
    try std.testing.expectEqual(@as(?usize, 1), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));

    // Full 64-slot buffer with all zombie members must also return >= 1.
    FakeLibproc.next_read = .{ .len = @sizeOf(Darwin.ProcBsdInfo), .errno = .SUCCESS };
    FakeLibproc.next_status = Darwin.process_status_zombie;
    try std.testing.expectEqual(@as(?usize, 1), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));

    // Unreadable members count individually even when the buffer is full.
    FakeLibproc.next_read = .{ .len = 0, .errno = .PERM };
    try std.testing.expectEqual(@as(?usize, 64), darwinProcessGroupLiveMemberCountWith(FakeLibproc, 7));
}

test "FXC-2260: macOS darwinProcessGroupLiveMemberCount checks invalid, empty, and launchd groups" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    try std.testing.expectEqual(@as(?usize, null), darwinProcessGroupLiveMemberCount(0));
    try std.testing.expectEqual(@as(?usize, null), darwinProcessGroupLiveMemberCount(-1));

    var dead_child = try std.process.spawn(std.testing.io, .{
        .argv = &.{"/usr/bin/true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const dead_pgid = dead_child.id.?;
    _ = try dead_child.wait(std.testing.io);
    try std.testing.expectEqual(@as(?usize, 0), darwinProcessGroupLiveMemberCount(dead_pgid));

    if (std.c.geteuid() != 0) {
        const launchd_live = darwinProcessGroupLiveMemberCount(1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(launchd_live >= 1);
    }
}

/// True when `pid` has exited, its parent has not collected it yet, and it
/// started at the time the macOS identity token `token` names. The lookup that
/// makes those tokens does not see an exited process that is still waiting to
/// be collected, so its owner would take it for gone; this one does. It is
/// false everywhere else, where the identity check sees such a process.
pub fn exitedUncollectedSince(pid: std.posix.pid_t, token: process_identity.ProcessInstanceToken) bool {
    if (comptime builtin.target.os.tag != .macos) return false;
    const start = token.macos_start orelse return false;
    var info: Darwin.ProcBsdInfo = undefined;
    // The last argument asks for exited processes as well.
    const read_len = darwin_pidinfo.Libc.proc_pidinfo(pid, Darwin.proc_pid_bsd_info, 1, &info, @sizeOf(Darwin.ProcBsdInfo));
    if (read_len != @sizeOf(Darwin.ProcBsdInfo)) return false;
    return info.pbi_status == Darwin.process_status_zombie and
        info.pbi_start_tvsec == start.seconds and
        info.pbi_start_tvusec == start.microseconds;
}

test "an exited child that is not collected yet is found by its start time" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // `cat` ends when its input does.
    var child = try std.process.spawn(io, .{
        .argv = &.{"cat"},
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const pid = child.id.?;
    const started_us = (try captureSnapshot(alloc, pid)).started_at_us orelse return error.TestNoStartTime;
    const token = try testMacOSToken(started_us);
    const other_start = try testMacOSToken(started_us + 1);
    try std.testing.expect(!exitedUncollectedSince(pid, token));

    child.stdin.?.close(io);
    child.stdin = null;
    _ = try waitUntilExitedUncollected(pid);
    try std.testing.expect(exitedUncollectedSince(pid, token));
    try std.testing.expect(!exitedUncollectedSince(pid, other_start));

    _ = try child.wait(io);
    try std.testing.expect(!exitedUncollectedSince(pid, token));
}

test "a child is held until it is collected, and no other pid is" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    // `cat` ends when its input does.
    var child = try std.process.spawn(io, .{
        .argv = &.{"cat"},
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const pid = child.id.?;
    try std.testing.expect(childHeldUntilCollected(pid));

    child.stdin.?.close(io);
    child.stdin = null;
    _ = try waitUntilExitedUncollected(pid);
    try std.testing.expect(childHeldUntilCollected(pid));

    _ = try child.wait(io);
    try std.testing.expect(!childHeldUntilCollected(pid));
    try std.testing.expect(!childHeldUntilCollected(std.c.getpid()));
    try std.testing.expect(!childHeldUntilCollected(1));
    try std.testing.expect(!childHeldUntilCollected(0));
    try std.testing.expect(!childHeldUntilCollected(-1));
}

test "a child that exited is held until it is collected, though SIGCHLD is ignored" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    _ = try waitUntilExitedUncollected(pid);

    // The state macOS leaves fx in when a parent that ignored SIGCHLD started
    // it: the action says ignored, and the kernel still keeps the exited
    // child. Linux keeps a child that exited before the action was set.
    const ignored = testing_child_signal.IgnoredChildSignal.begin();
    const uncollected = exitedChildIsUncollected(pid);
    const held = childHeldUntilCollected(pid);
    ignored.restore();
    if (builtin.target.os.tag == .linux) try std.testing.expect(uncollected);
    try std.testing.expectEqual(uncollected, held);
    if (uncollected) _ = try child.wait(io);
}

test "a wait that saw a stop goes back to a blocking wait once the child has nothing to report" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    // A child that runs and was never stopped. It ends by itself, so a wait
    // that looks until the child exits comes back too, and late.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "2" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const pid = child.id.?;

    waitWhileStopped(pid);
    try std.testing.expect(childIsRunning(pid));
}

test "the kernel collects exited children itself only while SIGCHLD is ignored or SA_NOCLDWAIT is set" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const empty = std.posix.sigemptyset();
    try std.testing.expect(!actionCollectsExitedChildren(.{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = empty, .flags = 0 }));
    try std.testing.expect(actionCollectsExitedChildren(.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = empty, .flags = 0 }));
    try std.testing.expect(actionCollectsExitedChildren(.{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = empty, .flags = std.posix.SA.NOCLDWAIT }));
}

test "a child is running until it exits, whatever fx does with SIGCHLD, and no other pid is" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    // `cat` ends when its input does.
    var child = try std.process.spawn(io, .{
        .argv = &.{"cat"},
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    const pid = child.id.?;
    try std.testing.expect(childIsRunning(pid));

    // As a parent that ignores SIGCHLD leaves fx. The child is still running,
    // and the action is back at its default before it exits, so the kernel
    // keeps it for the wait below.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.CHLD, &ignore, &previous);
    const collects_while_ignored = kernelCollectsExitedChildren();
    const running_while_ignored = childIsRunning(pid);
    const held_while_ignored = childHeldUntilCollected(pid);
    std.posix.sigaction(std.posix.SIG.CHLD, &previous, null);
    try std.testing.expect(collects_while_ignored);
    try std.testing.expect(running_while_ignored);
    try std.testing.expect(!held_while_ignored);

    child.stdin.?.close(io);
    child.stdin = null;
    _ = try waitUntilExitedUncollected(pid);
    try std.testing.expect(!childIsRunning(pid));
    try std.testing.expect(exitedChildIsUncollected(pid));

    _ = try child.wait(io);
    try std.testing.expect(!childIsRunning(pid));
    try std.testing.expect(!childIsRunning(std.c.getpid()));
    try std.testing.expect(!childIsRunning(1));
    try std.testing.expect(!childIsRunning(0));
    try std.testing.expect(!childIsRunning(-1));
}

test "no pid of 0 or less is an exited child" {
    try std.testing.expect(!exitedChildIsUncollected(0));
    try std.testing.expect(!exitedChildIsUncollected(-1));
}

/// A macOS token for a process that started `started_us` microseconds after the epoch.
fn testMacOSToken(started_us: u64) !process_identity.ProcessInstanceToken {
    var buffer: [128]u8 = undefined;
    return process_identity.ProcessInstanceToken.parse(try std.mem.print(
        &buffer,
        "macos:00112233445566778899aabbccddeeff:{d}:{d}",
        .{ started_us / std.time.us_per_s, started_us % std.time.us_per_s },
    ));
}

/// How a child of this process ended.
pub const ChildEnd = union(enum) {
    exited: u8,
    /// Killed by a signal, whether or not it dumped core: the signal's number.
    signaled: u32,
};

extern "c" fn waitid(id_type: c_uint, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;

const wait_for_pid: c_uint = 1; // P_PID
const wait_no_hang: c_int = 0x1; // WNOHANG
const wait_exited: c_int = 0x4; // WEXITED
/// WNOWAIT: report the child and leave it uncollected.
const wait_leave_waitable: c_int = if (builtin.target.os.tag == .linux) 0x1000000 else 0x20;
const child_exited_code: i32 = 1; // CLD_EXITED
const child_killed_code: i32 = 2; // CLD_KILLED
const child_dumped_code: i32 = 3; // CLD_DUMPED

/// Blocks until `pid`, a child of this process, has ended, and tells how. The
/// child stays uncollected: it remains a process table entry, so its pid, its
/// process group id and its session id stay reserved for it until the owner
/// collects it with `std.process.Child.wait`. Only that call may collect it.
/// A pid of 0 or less names no one child, so it fails. A child that only
/// stopped has not ended, so the wait goes on.
pub fn waitUntilExitedUncollected(pid: std.posix.pid_t) !ChildEnd {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) {
        return error.ProcessTreeUnsupported;
    }
    if (pid <= 0) return error.WaitForChildFailed;
    var info: std.c.siginfo_t = undefined;
    while (true) {
        @memset(std.mem.asBytes(&info), 0);
        const result = waitid(wait_for_pid, @intCast(pid), &info, wait_exited | wait_leave_waitable);
        switch (std.c.errno(result)) {
            .SUCCESS => if (reportsExit(info.code)) break,
            .INTR => continue,
            else => return error.WaitForChildFailed,
        }
        // macOS reports a child that only stopped, though only exits were
        // asked for, and reports it again at once to the next such wait, so
        // the child is looked at in steps until it no longer runs.
        waitWhileStopped(pid);
    }
    const status: u32 = @bitCast(switch (builtin.target.os.tag) {
        .linux => info.fields.common.second.sigchld.status,
        else => info.status,
    });
    if (info.code == child_exited_code) return .{ .exited = @truncate(status) };
    return .{ .signaled = status };
}

/// Whether `pid` is a child of this process that the kernel keeps until this
/// process collects it, while it runs, while it exits, and after it has
/// exited, so that `pid` names no other process until then. It is false for
/// a pid that is no child of this process or was collected already, and for
/// a running child while SIGCHLD is ignored, which fx keeps from a parent
/// that ignored it: the kernel may then collect the child itself when it
/// exits and free its pid at once. A child that exited and is not collected
/// is held whatever the SIGCHLD action says: macOS keeps an ignored SIGCHLD
/// across exec but not the collection that goes with it, and no kernel
/// collects a child that exited before SIGCHLD was ignored. It collects
/// nothing.
pub fn childHeldUntilCollected(pid: std.posix.pid_t) bool {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return false;
    return switch (peekChild(pid)) {
        .exited => true,
        .running, .stopped => !kernelCollectsExitedChildren(),
        .none => false,
    };
}

/// Whether the kernel collects this process's exited children itself instead
/// of keeping each for this process: while SIGCHLD is ignored or SA_NOCLDWAIT
/// is set, which fx keeps from a parent that set it. An exited child's pid is
/// then free at once, and `std.process.Child.wait` and `kill`, which collect
/// the child, find none.
pub fn kernelCollectsExitedChildren() bool {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return false;
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.CHLD, null, &current);
    return actionCollectsExitedChildren(current);
}

/// Whether, under the SIGCHLD action `action`, the kernel collects an exited
/// child itself instead of keeping it for its parent.
fn actionCollectsExitedChildren(action: std.posix.Sigaction) bool {
    if (action.handler.handler == std.posix.SIG.IGN) return true;
    return action.flags & std.posix.SA.NOCLDWAIT != 0;
}

/// Whether `pid` is a child of this process that has ended and is not
/// collected yet. It collects nothing.
pub fn exitedChildIsUncollected(pid: std.posix.pid_t) bool {
    return peekChild(pid) == .exited;
}

/// The first and the longest step of `waitWhileRunning`, in milliseconds.
const running_check_first_step_ms: i64 = 1;
const running_check_max_step_ms: i64 = 50;

/// Waits until `pid`, a child of this process, no longer runs, and collects
/// nothing: a child the kernel keeps for this process stays uncollected, so
/// its pid, and the group it leads, stay its own until its owner collects
/// it. It looks again in steps that grow to `running_check_max_step_ms`,
/// because no wait for one child ends at a cancel, and an `io` cancel ends
/// this wait with `error.Canceled`. It also ends for a pid that is no child
/// of this process.
pub fn waitWhileRunning(io: std.Io, pid: std.posix.pid_t) std.Io.Cancelable!void {
    var step_ms = running_check_first_step_ms;
    while (childIsRunning(pid)) {
        try io.sleep(.fromMilliseconds(step_ms), .awake);
        step_ms = @min(step_ms * 2, running_check_max_step_ms);
    }
}

/// Waits, without a cancel, while waitid reports `pid` as stopped, for
/// `waitUntilExitedUncollected`, whose callers wait on threads of their own.
/// It looks in steps, since such a report comes back at once to a blocking
/// wait, and returns as soon as the child has nothing to report, so the
/// caller goes back to a blocking wait for a child that went on.
fn waitWhileStopped(pid: std.posix.pid_t) void {
    var step_ms = running_check_first_step_ms;
    while (peekChild(pid) == .stopped) {
        io_mod.sleep(@intCast(step_ms * std.time.ns_per_ms));
        step_ms = @min(step_ms * 2, running_check_max_step_ms);
    }
}

/// Whether `pid` is a child of this process that has not exited. A running
/// process keeps its pid, so while it runs `pid`, and the process group it
/// leads, name it whatever fx does with SIGCHLD. The answer holds only until
/// the child exits, which can be as soon as this returns. It is false for an
/// exited child, collected or not, and for a pid that is no child of this
/// process. It collects nothing.
pub fn childIsRunning(pid: std.posix.pid_t) bool {
    return switch (peekChild(pid)) {
        .running, .stopped => true,
        .exited, .none => false,
    };
}

/// What waitid tells about `pid` without waiting, and without collecting it.
const ChildPeek = enum {
    /// A child of this process that has not exited and has nothing to report.
    running,
    /// A child of this process that has not exited, which waitid reports
    /// though only exits were asked for: macOS reports a child that stopped,
    /// or that went on after a stop.
    stopped,
    /// A child of this process that has exited and is not collected.
    exited,
    /// No child of this process: a pid of 0 or less, another process, or a
    /// child that this process or the kernel has collected.
    none,
};

/// The one waitid call that `childHeldUntilCollected`, `exitedChildIsUncollected`
/// and `childIsRunning` read, so that they cannot drift apart.
fn peekChild(pid: std.posix.pid_t) ChildPeek {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return .none;
    if (pid <= 0) return .none;
    var info: std.c.siginfo_t = undefined;
    while (true) {
        // A child with nothing to report leaves the pid at 0.
        @memset(std.mem.asBytes(&info), 0);
        const result = waitid(wait_for_pid, @intCast(pid), &info, wait_exited | wait_leave_waitable | wait_no_hang);
        switch (std.c.errno(result)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return .none,
        }
    }
    const reported = switch (builtin.target.os.tag) {
        .linux => info.fields.common.first.piduid.pid,
        else => info.pid,
    };
    if (reported == 0) return .running;
    if (reported != pid) return .none;
    // "a stopped child still runs and is held, and is no exited one".
    return if (reportsExit(info.code)) .exited else .stopped;
}

/// Whether a waitid report's code says the child ended: by exiting, or by
/// a signal, with or without a core dump (CLD_EXITED, CLD_KILLED,
/// CLD_DUMPED), and not that it stopped or went on.
fn reportsExit(code: i32) bool {
    return code == child_exited_code or code == child_killed_code or code == child_dumped_code;
}

test "Linux proc helpers treat missing process data as vanished" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expect(
        (try openLinuxProcDir("/proc/self/fx-process-tree-missing")) == null,
    );
    try std.testing.expect(
        (try openLinuxProcFile("/proc/self/fx-process-tree-missing")) == null,
    );
}

test "process-group exclusion preserves the captured command grace" {
    try std.testing.expect(shouldSignalProcess(41, null));
    try std.testing.expect(!shouldSignalProcess(41, 41));
    try std.testing.expect(shouldSignalProcess(42, 41));
    try std.testing.expect(!shouldSignalProcess(null, 41));
}

test "stale process identities cannot become traversal roots" {
    try std.testing.expect(shouldTraverseParent(
        .{ .linux_start_ticks = 41 },
        .{ .linux_start_ticks = 41 },
    ));
    try std.testing.expect(!shouldTraverseParent(
        .{ .linux_start_ticks = 41 },
        .{ .linux_start_ticks = 42 },
    ));
    try std.testing.expect(!shouldTraverseParent(
        .{ .linux_start_ticks = 41 },
        .{ .macos_unique_id = 41 },
    ));
}

test "child admission binds the observed process to its expected parent" {
    const snapshot = ProcessSnapshot{
        .identity = .{ .linux_start_ticks = 42 },
        .parent_pid = 17,
    };
    try std.testing.expect(snapshotBelongsToParent(snapshot, 17));
    try std.testing.expect(!snapshotBelongsToParent(snapshot, 18));
}

test "macOS lineage identity matches only the same unique process" {
    try std.testing.expect(identityHasMacOSUniqueId(
        .{ .macos_unique_id = 42 },
        42,
    ));
    try std.testing.expect(!identityHasMacOSUniqueId(
        .{ .macos_unique_id = 42 },
        43,
    ));
    try std.testing.expect(!identityHasMacOSUniqueId(
        .{ .linux_start_ticks = 42 },
        42,
    ));
}

test "checked signal delivery distinguishes vanished stale and failed targets" {
    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                11 => error.ProcessNotFound,
                12 => error.ProcessIdentityUnavailable,
                13 => .{
                    .identity = .{ .linux_start_ticks = 113 },
                    .parent_pid = 1,
                },
                else => .{
                    .identity = .{ .linux_start_ticks = @intCast(pid) },
                    .parent_pid = 1,
                },
            };
        }

        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            return switch (pid) {
                14 => .vanished,
                15 => .unavailable,
                16 => .{ .found = 41 },
                else => .{ .found = pid + 100 },
            };
        }

        fn send(pid: std.posix.pid_t, _: std.posix.SIG) std.posix.KillError!void {
            return switch (pid) {
                17 => error.PermissionDenied,
                18 => error.ProcessNotFound,
                else => {},
            };
        }
    };

    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    for (10..19) |pid| {
        try tracker.processes.append(std.testing.allocator, .{
            .pid = @intCast(pid),
            .identity = .{ .linux_start_ticks = pid },
        });
    }

    const summary = tracker.signalProcessesWith(
        std.posix.SIG.TERM,
        41,
        FakeEffects,
    );
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    try std.testing.expect(summary.incomplete);
}

test "checked signal delivery keeps vanished stale and excluded targets complete" {
    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            if (pid == 21) return error.ProcessNotFound;
            return .{
                .identity = .{ .linux_start_ticks = if (pid == 22) 122 else @as(u64, @intCast(pid)) },
                .parent_pid = 1,
            };
        }

        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            return switch (pid) {
                23 => .vanished,
                else => .{ .found = 41 },
            };
        }

        fn send(_: std.posix.pid_t, _: std.posix.SIG) std.posix.KillError!void {
            return;
        }
    };

    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    for (21..25) |pid| {
        try tracker.processes.append(std.testing.allocator, .{
            .pid = @intCast(pid),
            .identity = .{ .linux_start_ticks = pid },
        });
    }

    const summary = tracker.signalProcessesWith(
        std.posix.SIG.TERM,
        41,
        FakeEffects,
    );
    try std.testing.expectEqual(@as(usize, 0), summary.delivered);
    try std.testing.expect(!summary.incomplete);
}

/// Process 41 exists and cannot be read, like a process `sudo` owns. 42 reads
/// fine, and every other process is gone.
const UnreadableProcessEffects = struct {
    var sent: [4]std.posix.pid_t = undefined;
    var sent_count: usize = 0;
    var list_calls: usize = 0;

    fn reset() void {
        sent_count = 0;
        list_calls = 0;
    }

    fn lineageScanSupported() bool {
        return true;
    }

    fn ownPid() std.posix.pid_t {
        return 100;
    }

    /// Lists no process, and counts each lineage scan that asks for the list.
    fn list(_: Allocator, _: *std.ArrayList(std.posix.pid_t)) !void {
        list_calls += 1;
    }

    fn listChildren(_: std.posix.pid_t, _: []std.posix.pid_t) c_int {
        return 0;
    }

    fn listTaskIds(_: Allocator, _: std.posix.pid_t, _: *std.ArrayList(std.posix.pid_t)) !void {}

    fn listTaskChildren(
        _: Allocator,
        _: std.posix.pid_t,
        _: std.posix.pid_t,
        _: *std.ArrayList(std.posix.pid_t),
    ) !void {}

    fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        return switch (pid) {
            41 => error.ProcessIdentityUnavailable,
            42 => .{
                .identity = .{ .linux_start_ticks = 42 },
                .parent_pid = 40,
            },
            else => error.ProcessNotFound,
        };
    }

    fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
        return .{ .found = pid };
    }

    fn send(pid: std.posix.pid_t, _: std.posix.SIG) std.posix.KillError!void {
        sent[sent_count] = pid;
        sent_count += 1;
    }
};

test "a listing finds every child of a process with more children than one read of its list returns" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    // The parent starts 1,500 children, then writes a byte to a named pipe.
    // One read of its `children` list returns at most about a page, which
    // 1,500 pids of 4 digits or more do not fit in. Each child ends by itself
    // after a minute, in case the test does not.
    var ready_path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const ready_path = try std.mem.printSentinel(&ready_path_buf, "{s}/ready", .{dir}, 0);
    const fifo = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    if (fifo.mkfifo(ready_path, 0o600) != 0) return error.PipeFailed;
    const ready = std.c.open(ready_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    if (ready < 0) return error.PipeFailed;
    defer _ = std.c.close(ready);
    const script =
        \\import os, signal, sys
        \\for _ in range(1500):
        \\    if os.fork() == 0:
        \\        signal.alarm(60)
        \\        signal.pause()
        \\        os._exit(0)
        \\os.write(os.open(sys.argv[1], os.O_WRONLY), b"x")
        \\signal.pause()
    ;
    var child = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/env", "python3", "-c", script, ready_path }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer child.kill(io);
    var fds = [_]std.posix.pollfd{.{ .fd = ready, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((try std.posix.poll(&fds, 30_000)) == 0) return error.TestChildrenNeverStarted;
    var tree = try Tracker.init(alloc);
    defer tree.deinit();
    defer _ = tree.signalAll(.KILL);
    try tree.refresh(child.id.?);
    var live: usize = 0;
    for (tree.processes.items) |process| {
        if (!process.exited) live += 1;
    }
    try std.testing.expectEqual(@as(usize, 1500), live);
}

test "a scan skips a child it cannot read and still tracks its sibling" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try tracker.trackChildWith(41, 40, UnreadableProcessEffects);
    try tracker.trackChildWith(42, 40, UnreadableProcessEffects);

    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expectEqual(@as(std.posix.pid_t, 42), tracker.processes.items[0].pid);
    try std.testing.expect(tracker.scan_incomplete);
}

test "a scan does not say incomplete for a child that ended" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try tracker.trackChildWith(43, 40, UnreadableProcessEffects);

    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
    try std.testing.expect(!tracker.scan_incomplete);
}

test "a signal pass reaches the readable child, never the unreadable one, and reports complete" {
    const effects = UnreadableProcessEffects;
    effects.reset();
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    try tracker.trackChildWith(41, 40, effects);
    try tracker.trackChildWith(42, 40, effects);

    const summary = tracker.signalProcessesWith(std.posix.SIG.TERM, null, effects);

    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    try std.testing.expect(!summary.incomplete);
    try std.testing.expect(tracker.scan_incomplete);
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{42}, effects.sent[0..effects.sent_count]);
}

test "a signal pass after a scan that skipped nothing is complete" {
    const effects = UnreadableProcessEffects;
    effects.reset();
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    try tracker.trackChildWith(42, 40, effects);

    const summary = tracker.signalProcessesWith(std.posix.SIG.TERM, null, effects);

    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    try std.testing.expect(!summary.incomplete);
}

test "a refresh whose root cannot be read succeeds and says incomplete" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try tracker.refreshWith(41, UnreadableProcessEffects);

    try std.testing.expect(tracker.root == null);
    try std.testing.expect(tracker.scan_incomplete);
}

test "a refresh finds a tracked parent that can no longer be read and says incomplete" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    try tracker.processes.append(std.testing.allocator, .{
        .pid = 41,
        .identity = .{ .linux_start_ticks = 41 },
    });

    // The root ended, so only the tracked parent is read.
    try tracker.refreshWith(43, UnreadableProcessEffects);

    try std.testing.expect(tracker.scan_incomplete);
}

test "a refresh whose root and tracked parents ended says complete" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    try tracker.processes.append(std.testing.allocator, .{
        .pid = 44,
        .identity = .{ .linux_start_ticks = 44 },
    });

    try tracker.refreshWith(43, UnreadableProcessEffects);

    try std.testing.expect(!tracker.scan_incomplete);
}

test "a refresh whose root cannot be read scans the lineage through the effects" {
    UnreadableProcessEffects.reset();
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try tracker.refreshWith(41, UnreadableProcessEffects);

    try std.testing.expectEqual(@as(usize, 1), UnreadableProcessEffects.list_calls);
}

/// Passes allocations to `child` and counts the ones that ask for new memory.
const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = free,
            },
        };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// A libproc list of `count` pids, numbered from 1.
const ManyPids = struct {
    var total: usize = 0;

    fn count(buffer: ?*anyopaque, buffer_size: c_int) c_int {
        const raw = buffer orelse return @intCast(total);
        const slots: [*]std.posix.pid_t = @ptrCast(@alignCast(raw));
        const room = @as(usize, @intCast(buffer_size)) / @sizeOf(std.posix.pid_t);
        const fit = @min(total, room);
        for (slots[0..fit], 0..) |*slot, index| slot.* = @intCast(index + 1);
        return @intCast(fit);
    }
};

test "a macOS pid list reserves its size once, so its appends never regrow it" {
    ManyPids.total = 2000;
    var counted = CountingAllocator{ .child = std.testing.allocator };
    var out: std.ArrayList(std.posix.pid_t) = .empty;
    defer out.deinit(counted.allocator());

    try listMacOSProcessIdsWith(ManyPids, counted.allocator(), &out);

    try std.testing.expectEqual(@as(usize, 2000), out.items.len);
    // One allocation for the scratch buffer and one for the reserve.
    try std.testing.expect(counted.allocs <= 2);
}

test "the real macOS pid list reserves its size once" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var counted = CountingAllocator{ .child = std.testing.allocator };
    var out: std.ArrayList(std.posix.pid_t) = .empty;
    defer out.deinit(counted.allocator());

    try listMacOSProcessIds(counted.allocator(), &out);

    try std.testing.expect(out.items.len > 1);
    try std.testing.expect(counted.allocs <= 2);
}

/// A lineage scan over a fixed pid list and fixed snapshots. `list` and
/// `capture` count their calls, so a test can see which ones ran.
const LineageEffects = struct {
    const Entry = struct {
        pid: std.posix.pid_t,
        snapshot: ProcessSnapshot,
    };

    var supported: bool = true;
    var list_error: ?anyerror = null;
    var listed: []const std.posix.pid_t = &.{};
    var entries: []const Entry = &.{};
    var list_calls: usize = 0;
    var capture_calls: usize = 0;

    fn reset() void {
        supported = true;
        list_error = null;
        listed = &.{};
        entries = &.{};
        list_calls = 0;
        capture_calls = 0;
    }

    fn lineageScanSupported() bool {
        return supported;
    }

    fn ownPid() std.posix.pid_t {
        return 1;
    }

    fn list(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
        list_calls += 1;
        if (list_error) |err| return err;
        try out.appendSlice(alloc, listed);
    }

    fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        capture_calls += 1;
        for (entries) |entry| {
            if (entry.pid == pid) return entry.snapshot;
        }
        return error.ProcessNotFound;
    }
};

test "a lineage scan on a platform without one reads no list and captures nothing" {
    LineageEffects.reset();
    LineageEffects.supported = false;
    LineageEffects.listed = &.{ 30, 31 };
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try std.testing.expect(!try tracker.refreshLineageProcessesWith(LineageEffects));

    try std.testing.expectEqual(@as(usize, 0), LineageEffects.list_calls);
    try std.testing.expectEqual(@as(usize, 0), LineageEffects.capture_calls);
    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
}

test "a lineage scan returns out-of-memory from its pid list" {
    LineageEffects.reset();
    LineageEffects.list_error = error.OutOfMemory;
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try std.testing.expectError(
        error.OutOfMemory,
        tracker.refreshLineageProcessesWith(LineageEffects),
    );
}

test "a lineage scan treats any other pid-list failure as no lineage to find" {
    LineageEffects.reset();
    LineageEffects.list_error = error.ProcessTreeInspectionFailed;
    LineageEffects.entries = &.{.{
        .pid = 30,
        .snapshot = .{ .identity = .{ .macos_unique_id = 30 }, .parent_pid = 1, .parent_unique_id = 10 },
    }};
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    try std.testing.expect(!try tracker.refreshLineageProcessesWith(LineageEffects));

    try std.testing.expectEqual(@as(usize, 0), LineageEffects.capture_calls);
    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
}

test "a lineage scan keeps finding parents until no new process joins" {
    LineageEffects.reset();
    // Listed child first: 32 can join only after 31, and 31 only after 30.
    LineageEffects.listed = &.{ 32, 31, 30 };
    LineageEffects.entries = &.{
        .{ .pid = 30, .snapshot = .{ .identity = .{ .macos_unique_id = 30 }, .parent_pid = 1, .parent_unique_id = 10 } },
        .{ .pid = 31, .snapshot = .{ .identity = .{ .macos_unique_id = 31 }, .parent_pid = 30, .parent_unique_id = 30 } },
        .{ .pid = 32, .snapshot = .{ .identity = .{ .macos_unique_id = 32 }, .parent_pid = 31, .parent_unique_id = 31 } },
    };
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    tracker.root = .{ .pid = 10, .identity = .{ .macos_unique_id = 10 } };

    try std.testing.expect(try tracker.refreshLineageProcessesWith(LineageEffects));

    try std.testing.expectEqual(@as(usize, 3), tracker.processes.items.len);
    try std.testing.expectEqual(@as(std.posix.pid_t, 30), tracker.processes.items[0].pid);
    try std.testing.expectEqual(@as(std.posix.pid_t, 31), tracker.processes.items[1].pid);
    try std.testing.expectEqual(@as(std.posix.pid_t, 32), tracker.processes.items[2].pid);
}

/// A process tree of two readable processes: 41 is the root and lists child 42.
const RoutedChildrenEffects = struct {
    fn lineageScanSupported() bool {
        return false;
    }

    fn ownPid() std.posix.pid_t {
        return 1;
    }

    fn list(_: Allocator, _: *std.ArrayList(std.posix.pid_t)) !void {}

    fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        return switch (pid) {
            41 => .{ .identity = .{ .linux_start_ticks = 41 }, .parent_pid = 1 },
            42 => .{ .identity = .{ .linux_start_ticks = 42 }, .parent_pid = 41 },
            else => error.ProcessNotFound,
        };
    }

    fn listChildren(parent_pid: std.posix.pid_t, buffer: []std.posix.pid_t) c_int {
        if (parent_pid != 41 or buffer.len == 0) return 0;
        buffer[0] = 42;
        return 1;
    }

    fn listTaskIds(alloc: Allocator, parent_pid: std.posix.pid_t, out: *std.ArrayList(std.posix.pid_t)) !void {
        if (parent_pid == 41) try out.append(alloc, 41);
    }

    fn listTaskChildren(
        alloc: Allocator,
        parent_pid: std.posix.pid_t,
        tid: std.posix.pid_t,
        out: *std.ArrayList(std.posix.pid_t),
    ) !void {
        if (parent_pid == 41 and tid == 41) try out.append(alloc, 42);
    }
};

test "a refresh reads a readable root's children through the effects" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    tracker.macos_child_buffer = try std.testing.allocator.alloc(std.posix.pid_t, 8);

    try tracker.refreshWith(41, RoutedChildrenEffects);

    try std.testing.expect(tracker.root != null);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expectEqual(@as(std.posix.pid_t, 42), tracker.processes.items[0].pid);
}

test "a parent that cannot be read does not match and the scan says incomplete" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    const unreadable: TrackedProcess = .{ .pid = 41, .identity = .{ .linux_start_ticks = 41 } };
    try std.testing.expect(!try tracker.parentIdentityMatchesWith(unreadable, UnreadableProcessEffects));
    try std.testing.expect(tracker.scan_incomplete);
}

test "a parent that ended does not match and the scan stays complete" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();

    const ended: TrackedProcess = .{ .pid = 43, .identity = .{ .linux_start_ticks = 43 } };
    try std.testing.expect(!try tracker.parentIdentityMatchesWith(ended, UnreadableProcessEffects));
    try std.testing.expect(!tracker.scan_incomplete);
}

test "natural completion detaches only processes that left the command session" {
    const command_session: std.posix.pid_t = 500;
    try std.testing.expectEqual(
        CompletionStanding.attached,
        completionStanding(command_session, .{ .found = command_session }),
    );
    try std.testing.expectEqual(
        CompletionStanding.detached,
        completionStanding(command_session, .{ .found = 700 }),
    );
    try std.testing.expectEqual(
        CompletionStanding.attached,
        completionStanding(command_session, .unavailable),
    );
    try std.testing.expectEqual(
        CompletionStanding.gone,
        completionStanding(command_session, .vanished),
    );
}

test "natural completion stops attached processes and keeps detached daemons" {
    const FakeEffects = struct {
        var pids: [16]std.posix.pid_t = undefined;
        var signals: [16]std.posix.SIG = undefined;
        var sent_count: usize = 0;

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                35 => .{ .identity = .{ .linux_start_ticks = 999 }, .parent_pid = 1 },
                36 => .{
                    .identity = .{ .linux_start_ticks = 36 },
                    .parent_pid = 1,
                    .zombie = true,
                },
                else => .{
                    .identity = .{ .linux_start_ticks = @intCast(pid) },
                    .parent_pid = 1,
                },
            };
        }

        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            return .{ .found = pid };
        }

        fn session(pid: std.posix.pid_t) SessionState {
            return switch (pid) {
                30, 32 => .{ .found = 500 },
                34 => .vanished,
                37 => .unavailable,
                else => .{ .found = pid },
            };
        }

        fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
            pids[sent_count] = pid;
            signals[sent_count] = signal;
            sent_count += 1;
        }
    };

    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    for (30..38) |pid| {
        try tracker.processes.append(std.testing.allocator, .{
            .pid = @intCast(pid),
            .identity = .{ .linux_start_ticks = pid },
        });
    }

    FakeEffects.sent_count = 0;
    const completed = tracker.signalAttachedWith(std.posix.SIG.KILL, 500, FakeEffects);
    // The attached processes stop and then die. The daemons 31 and 33 get
    // no signal at all, not even the stop.
    const stop = std.posix.SIG.STOP;
    const kill = std.posix.SIG.KILL;
    try std.testing.expectEqualSlices(
        std.posix.pid_t,
        &.{ 30, 32, 37, 37, 32, 30 },
        FakeEffects.pids[0..FakeEffects.sent_count],
    );
    try std.testing.expectEqualSlices(
        std.posix.SIG,
        &.{ stop, stop, stop, kill, kill, kill },
        FakeEffects.signals[0..FakeEffects.sent_count],
    );
    try std.testing.expectEqual(@as(usize, 3), completed.delivery.delivered);
    try std.testing.expectEqual(@as(usize, 2), completed.kept_detached);
    try std.testing.expect(tracker.anyAttachedAliveWith(500, FakeEffects));

    var daemons_only = Tracker{ .alloc = std.testing.allocator };
    defer daemons_only.deinit();
    for ([_]std.posix.pid_t{ 31, 33 }) |pid| {
        try daemons_only.processes.append(std.testing.allocator, .{
            .pid = pid,
            .identity = .{ .linux_start_ticks = @intCast(pid) },
        });
    }
    try std.testing.expect(!daemons_only.anyAttachedAliveWith(500, FakeEffects));
}

test "a kill stops every tracked process before killing any" {
    const FakeEffects = struct {
        var pids: [16]std.posix.pid_t = undefined;
        var signals: [16]std.posix.SIG = undefined;
        var sent_count: usize = 0;

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return .{ .identity = .{ .linux_start_ticks = @intCast(pid) }, .parent_pid = 1 };
        }

        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            return .{ .found = pid };
        }

        fn session(_: std.posix.pid_t) SessionState {
            return .{ .found = 500 };
        }

        fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
            pids[sent_count] = pid;
            signals[sent_count] = signal;
            sent_count += 1;
        }

        fn expectSent(expected_pids: []const std.posix.pid_t, expected_signals: []const std.posix.SIG) !void {
            try std.testing.expectEqualSlices(std.posix.pid_t, expected_pids, pids[0..sent_count]);
            for (expected_signals, signals[0..sent_count]) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
        }
    };

    // The root 60 runs 61, which runs 62, as a shell runs `sleep 30; rm -rf out`.
    var tracker = Tracker{
        .alloc = std.testing.allocator,
        .root = .{ .pid = 60, .identity = .{ .linux_start_ticks = 60 } },
    };
    defer tracker.deinit();
    for ([_]std.posix.pid_t{ 61, 62 }) |pid| {
        try tracker.processes.append(std.testing.allocator, .{
            .pid = pid,
            .identity = .{ .linux_start_ticks = @intCast(pid) },
        });
    }
    const stop = std.posix.SIG.STOP;
    const kill = std.posix.SIG.KILL;
    // Parents stop first, so none is running to see a child stop or die.
    const pids = [_]std.posix.pid_t{ 60, 61, 62, 62, 61, 60 };
    const signals = [_]std.posix.SIG{ stop, stop, stop, kill, kill, kill };

    FakeEffects.sent_count = 0;
    const summary = tracker.signalProcessesWith(kill, null, FakeEffects);
    try FakeEffects.expectSent(&pids, &signals);
    try std.testing.expectEqual(@as(usize, 3), summary.delivered);

    FakeEffects.sent_count = 0;
    const completed = tracker.signalAttachedWith(kill, 500, FakeEffects);
    try FakeEffects.expectSent(&pids, &signals);
    try std.testing.expectEqual(@as(usize, 3), completed.delivery.delivered);

    // Other signals go out once.
    FakeEffects.sent_count = 0;
    _ = tracker.signalProcessesWith(std.posix.SIG.TERM, null, FakeEffects);
    try std.testing.expectEqual(@as(usize, 3), FakeEffects.sent_count);
}

test "a stopped child, an exited child, and a gone pid count as stopped, and a running one does not" {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var running = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const pid = running.id.?;
    try std.testing.expect(!try processIsStopped(alloc, pid));
    try std.posix.kill(pid, .STOP);
    // The stop lands a moment after kill(2) returns.
    const stopped = for (0..1_000) |_| {
        if (try processIsStopped(alloc, pid)) break true;
        io_mod.sleep(std.time.ns_per_ms);
    } else false;
    try std.testing.expect(stopped);
    try std.posix.kill(pid, .KILL);
    // Killed and not yet reaped, it has exited.
    const exited = for (0..1_000) |_| {
        if (!try processIsAlive(alloc, pid)) break true;
        io_mod.sleep(std.time.ns_per_ms);
    } else false;
    try std.testing.expect(exited);
    try std.testing.expect(try processIsStopped(alloc, pid));
    _ = try running.wait(io);
    try std.testing.expect(try processIsStopped(alloc, pid));
}

fn testStillRunning(pid: std.posix.pid_t) anyerror!bool {
    _ = pid;
    return false;
}

test "the stop wait counts a root whose stop has not landed, as it counts the processes it lists" {
    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    // A wait of 0 ms looks once, so a process that still runs is counted
    // without a wait.
    try std.testing.expectEqual(@as(usize, 0), tracker.waitForStops(0, &testStillRunning));
    // A root with nothing under it, such as a program a terminal runs with
    // exec: only its own stop keeps it from starting more.
    tracker.root = .{ .pid = 10, .identity = .{ .linux_start_ticks = 10 } };
    try std.testing.expectEqual(@as(usize, 1), tracker.waitForStops(0, &testStillRunning));
    try tracker.processes.append(std.testing.allocator, .{ .pid = 11, .identity = .{ .linux_start_ticks = 11 } });
    try std.testing.expectEqual(@as(usize, 2), tracker.waitForStops(0, &testStillRunning));
    // An exited root has no stop to wait for.
    tracker.root.?.exited = true;
    try std.testing.expectEqual(@as(usize, 1), tracker.waitForStops(0, &testStillRunning));
}

test "a kill resumes the processes it stopped but did not kill" {
    const FakeEffects = struct {
        var session_reads: usize = 0;
        var group_reads: usize = 0;
        var pids: [8]std.posix.pid_t = undefined;
        var signals: [8]std.posix.SIG = undefined;
        var sent_count: usize = 0;

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return .{ .identity = .{ .linux_start_ticks = @intCast(pid) }, .parent_pid = 1 };
        }

        // 71 joins process group 700 just after the stop pass reads its
        // group. 72 is always in it.
        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            switch (pid) {
                71 => {
                    group_reads += 1;
                    return .{ .found = if (group_reads == 1) 71 else 700 };
                },
                72 => return .{ .found = 700 },
                else => return .{ .found = pid },
            }
        }

        // 71 calls setsid() just after the stop pass reads its session.
        fn session(pid: std.posix.pid_t) SessionState {
            if (pid != 71) return .{ .found = 500 };
            session_reads += 1;
            return .{ .found = if (session_reads == 1) 500 else 71 };
        }

        fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
            pids[sent_count] = pid;
            signals[sent_count] = signal;
            sent_count += 1;
        }

        fn reset() void {
            session_reads = 0;
            group_reads = 0;
            sent_count = 0;
        }

        fn expectSent(expected_pids: []const std.posix.pid_t, expected_signals: []const std.posix.SIG) !void {
            try std.testing.expectEqualSlices(std.posix.pid_t, expected_pids, pids[0..sent_count]);
            try std.testing.expectEqualSlices(std.posix.SIG, expected_signals, signals[0..sent_count]);
        }
    };

    // The root 70 runs 71.
    var tracker = Tracker{
        .alloc = std.testing.allocator,
        .root = .{ .pid = 70, .identity = .{ .linux_start_ticks = 70 } },
    };
    defer tracker.deinit();
    try tracker.processes.append(std.testing.allocator, .{
        .pid = 71,
        .identity = .{ .linux_start_ticks = 71 },
    });
    const stop = std.posix.SIG.STOP;
    const kill = std.posix.SIG.KILL;
    const cont = std.posix.SIG.CONT;
    // 71 stops, then the kill skips it, so it is resumed instead of being
    // left stopped.
    const pids = [_]std.posix.pid_t{ 70, 71, 70, 71 };
    const signals = [_]std.posix.SIG{ stop, stop, kill, cont };

    // A forced kill that spares process group 700.
    FakeEffects.reset();
    const summary = tracker.signalProcessesWith(kill, 700, FakeEffects);
    try FakeEffects.expectSent(&pids, &signals);
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);

    // Natural-completion cleanup, which keeps 71 running as a daemon once
    // it has left the command's session.
    FakeEffects.reset();
    const completed = tracker.signalAttachedWith(kill, 500, FakeEffects);
    try FakeEffects.expectSent(&pids, &signals);
    try std.testing.expectEqual(@as(usize, 1), completed.delivery.delivered);
    try std.testing.expectEqual(@as(usize, 1), completed.kept_detached);

    // `stopAll` stops 72, the caller's own kill of group 700 misses it, and
    // the kill of everything outside that group resumes it.
    var grouped = Tracker{ .alloc = std.testing.allocator };
    defer grouped.deinit();
    try grouped.processes.append(std.testing.allocator, .{
        .pid = 72,
        .identity = .{ .linux_start_ticks = 72 },
    });
    FakeEffects.reset();
    grouped.stopProcessesWith(null, FakeEffects);
    _ = grouped.signalProcessesWith(kill, 700, FakeEffects);
    try FakeEffects.expectSent(&.{ 72, 72 }, &.{ stop, cont });
}

test "signalAllChecked counts what a signal reached, and a tree that ended is complete" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    var tracker = try Tracker.init(std.testing.allocator);
    defer tracker.deinit();
    try tracker.refresh(child.id.?);

    const reached = tracker.signalAllChecked(std.posix.SIG.TERM);
    try std.testing.expectEqual(@as(usize, 1), reached.delivered);
    try std.testing.expect(!reached.incomplete);

    _ = try child.wait(io);
    const ended = tracker.signalAllChecked(std.posix.SIG.TERM);
    try std.testing.expectEqual(@as(usize, 0), ended.delivered);
    try std.testing.expect(!ended.incomplete);
    try std.testing.expect(!tracker.scan_incomplete);
}

test "signalAllChecked says incomplete for a tracked process that macOS does not let this user read" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (captureSnapshot(std.testing.allocator, 1)) |_| {
        // This user can read pid 1, so there is no denial to show.
        return error.SkipZigTest;
    } else |_| {}
    var tracker = try Tracker.init(std.testing.allocator);
    defer tracker.deinit();
    // The identity is made up: a read that did succeed would not match it,
    // and nothing would be sent to pid 1.
    try tracker.processes.append(std.testing.allocator, .{
        .pid = 1,
        .identity = .{ .macos_unique_id = 1 },
    });
    const summary = tracker.signalAllChecked(std.posix.SIG.TERM);
    try std.testing.expectEqual(@as(usize, 0), summary.delivered);
    try std.testing.expect(summary.incomplete);
}

test "natural completion keeps an unreadable process attached and reports it" {
    const FakeEffects = struct {
        var sent_count: usize = 0;

        fn capture(
            _: Allocator,
            _: std.posix.pid_t,
        ) error{ ProcessNotFound, ProcessIdentityUnavailable }!ProcessSnapshot {
            return error.ProcessIdentityUnavailable;
        }

        fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
            return .{ .found = pid };
        }

        fn session(pid: std.posix.pid_t) SessionState {
            return .{ .found = pid };
        }

        fn send(_: std.posix.pid_t, _: std.posix.SIG) std.posix.KillError!void {
            sent_count += 1;
        }
    };

    var tracker = Tracker{ .alloc = std.testing.allocator };
    defer tracker.deinit();
    try tracker.processes.append(std.testing.allocator, .{
        .pid = 40,
        .identity = .{ .linux_start_ticks = 40 },
    });

    FakeEffects.sent_count = 0;
    const completed = tracker.signalAttachedWith(std.posix.SIG.KILL, 500, FakeEffects);
    // Without a snapshot the process cannot be signaled safely, but it is
    // neither kept as a daemon nor treated as gone.
    try std.testing.expectEqual(@as(usize, 0), FakeEffects.sent_count);
    try std.testing.expectEqual(@as(usize, 0), completed.delivery.delivered);
    try std.testing.expectEqual(@as(usize, 0), completed.kept_detached);
    try std.testing.expect(completed.delivery.incomplete);
    try std.testing.expect(tracker.anyAttachedAliveWith(500, FakeEffects));
}

test "session inspection separates the caller's session from a new one" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    const io = std.testing.io;
    const own_session = switch (inspectSession(0)) {
        .found => |session| session,
        .vanished, .unavailable => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(
        SessionState{ .found = own_session },
        inspectSession(std.c.getpid()),
    );

    var detached = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", "import os,sys,time; os.setsid(); sys.stdout.write('R'); sys.stdout.flush(); time.sleep(5)" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer detached.kill(io);
    var ready: [1]u8 = undefined;
    const ready_len = try detached.stdout.?.readStreaming(io, &.{&ready});
    try std.testing.expectEqual(@as(usize, 1), ready_len);

    const pid = detached.id.?;
    try std.testing.expectEqual(SessionState{ .found = pid }, inspectSession(pid));
    try std.testing.expectEqual(
        CompletionStanding.detached,
        completionStanding(own_session, inspectSession(pid)),
    );
}

/// A fake process table for `endSessionWith`. A kill removes the process.
const FakeSessionTable = struct {
    const Entry = struct {
        pid: std.posix.pid_t,
        session: std.posix.pid_t,
        zombie: bool = false,
    };

    var entries: [64]Entry = undefined;
    var count: usize = 0;
    var own_pid: std.posix.pid_t = 100;
    var own_session: SessionState = .{ .found = 90 };
    var killed: [64]std.posix.pid_t = undefined;
    var killed_count: usize = 0;
    var stopped_count: usize = 0;
    var list_calls: usize = 0;
    /// The next `forks_left` kills each start a process in `fork_into`, as a
    /// member that forks while it dies.
    var fork_into: std.posix.pid_t = 0;
    var forks_left: usize = 0;
    var next_pid: std.posix.pid_t = 400;
    /// The pid is taken over by a process of another session after its identity is read once.
    var reused_pid: ?std.posix.pid_t = null;
    var reused_reads: usize = 0;
    /// The pid is taken over right after its session is read once, so the identity read next is already the new process's.
    var swapped_pid: ?std.posix.pid_t = null;
    var swapped_reads: usize = 0;
    /// The session of this pid cannot be read.
    var unreadable_pid: ?std.posix.pid_t = null;
    /// This pid ended after the list: reading its session finds it gone.
    var vanished_pid: ?std.posix.pid_t = null;
    /// The session of this pid reads once, and cannot be read from then on.
    var unreadable_later_pid: ?std.posix.pid_t = null;
    var unreadable_later_reads: usize = 0;
    /// The identity of this pid cannot be read: `capture` fails with `capture_error`.
    var unidentifiable_pid: ?std.posix.pid_t = null;
    var capture_error: anyerror = error.AccessDenied;
    /// A process of `late_member_session` that exists only once the
    /// `late_member_after_list`th list has been returned, as one that starts
    /// while the list is read.
    var late_member_pid: std.posix.pid_t = 0;
    var late_member_session: std.posix.pid_t = 0;
    var late_member_after_list: usize = 0;

    fn reset() void {
        count = 0;
        own_pid = 100;
        own_session = .{ .found = 90 };
        killed_count = 0;
        stopped_count = 0;
        list_calls = 0;
        forks_left = 0;
        next_pid = 400;
        reused_pid = null;
        reused_reads = 0;
        swapped_pid = null;
        swapped_reads = 0;
        unreadable_pid = null;
        vanished_pid = null;
        unreadable_later_pid = null;
        unreadable_later_reads = 0;
        unidentifiable_pid = null;
        capture_error = error.AccessDenied;
        late_member_after_list = 0;
    }

    fn add(pid: std.posix.pid_t, session_id: std.posix.pid_t, zombie: bool) void {
        entries[count] = .{ .pid = pid, .session = session_id, .zombie = zombie };
        count += 1;
    }

    fn find(pid: std.posix.pid_t) ?usize {
        for (entries[0..count], 0..) |entry, index| {
            if (entry.pid == pid) return index;
        }
        return null;
    }

    fn expectKilled(expected: []const std.posix.pid_t) !void {
        var sorted: [64]std.posix.pid_t = undefined;
        @memcpy(sorted[0..killed_count], killed[0..killed_count]);
        std.mem.sort(std.posix.pid_t, sorted[0..killed_count], {}, std.sort.asc(std.posix.pid_t));
        try std.testing.expectEqualSlices(std.posix.pid_t, expected, sorted[0..killed_count]);
    }

    fn ownPid() std.posix.pid_t {
        return own_pid;
    }

    fn list(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
        list_calls += 1;
        for (entries[0..count]) |entry| try out.append(alloc, entry.pid);
        if (list_calls == late_member_after_list) add(late_member_pid, late_member_session, false);
    }

    fn session(pid: std.posix.pid_t) SessionState {
        if (pid == own_pid) return own_session;
        const index = find(pid) orelse return .vanished;
        if (unreadable_pid == pid) return .unavailable;
        if (vanished_pid == pid) return .vanished;
        if (unreadable_later_pid == pid) {
            unreadable_later_reads += 1;
            if (unreadable_later_reads > 1) return .unavailable;
        }
        if (reused_pid == pid and reused_reads > 1) return .{ .found = 999 };
        if (swapped_pid == pid) {
            swapped_reads += 1;
            if (swapped_reads > 1) return .{ .found = 999 };
        }
        return .{ .found = entries[index].session };
    }

    fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        const index = find(pid) orelse return error.ProcessNotFound;
        if (unidentifiable_pid == pid) return capture_error;
        var ticks: u64 = @intCast(pid);
        if (reused_pid == pid) {
            reused_reads += 1;
            if (reused_reads > 1) ticks += 1000;
        }
        if (swapped_pid == pid and swapped_reads > 0) ticks += 1000;
        return .{
            .identity = .{ .linux_start_ticks = ticks },
            .parent_pid = 1,
            .zombie = entries[index].zombie,
        };
    }

    fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
        return .{ .found = pid };
    }

    fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
        const index = find(pid) orelse return error.ProcessNotFound;
        if (signal == std.posix.SIG.STOP) stopped_count += 1;
        if (signal != std.posix.SIG.KILL) return;
        killed[killed_count] = pid;
        killed_count += 1;
        entries[index] = entries[count - 1];
        count -= 1;
        if (forks_left > 0) {
            forks_left -= 1;
            add(next_pid, fork_into, false);
            next_pid += 1;
        }
    }
};

test "ending a session kills its members and nothing else" {
    const table = FakeSessionTable;
    table.reset();
    // The leader 200 and its members 201 and 202 share a session. Another
    // session, a member that is already a zombie, init, and this process
    // (100, in the session of pid 90) do not count.
    table.add(1, 200, false);
    table.add(100, 200, false);
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    table.add(203, 200, true);
    table.add(300, 300, false);
    table.add(301, 90, false);

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{ 201, 202 });
    try std.testing.expectEqual(@as(usize, 2), summary.delivered);
    try std.testing.expect(!summary.incomplete);
    // Both were stopped before either was killed.
    try std.testing.expectEqual(@as(usize, 2), table.stopped_count);
}

test "ending a session looks again for a member that starts while the kill runs" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(300, 300, false);
    // The kill of 201 starts 400, which the next pass finds.
    table.fork_into = 200;
    table.forks_left = 1;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{ 201, 400 }, table.killed[0..table.killed_count]);
    try std.testing.expectEqual(@as(usize, 2), summary.delivered);
    // Two passes that killed, and a third that found the session empty.
    try std.testing.expectEqual(@as(usize, 3), table.list_calls);
    try std.testing.expect(!summary.incomplete);
}

test "ending a session stops looking after a bounded number of passes" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.fork_into = 200;
    table.forks_left = 1000;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    // Every kill started another member, and the loop still ended.
    try std.testing.expectEqual(session_end_passes, table.list_calls);
    try std.testing.expectEqual(session_end_passes, table.killed_count);
    // No pass found the session empty, so the result says it may not be.
    try std.testing.expect(summary.incomplete);
}

test "ending a session says incomplete for a member whose identity cannot be read" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    table.unidentifiable_pid = 202;

    // The readable member is killed. The other is never signalled, since its
    // identity is unknown, and the result says that it may still run.
    const with_sibling = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{201});
    try std.testing.expect(with_sibling.incomplete);

    // The same when it is the only member left.
    table.reset();
    table.add(200, 200, false);
    table.add(202, 200, false);
    table.unidentifiable_pid = 202;
    const alone = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
    try std.testing.expectEqual(@as(usize, 0), alone.delivered);
    try std.testing.expect(alone.incomplete);
}

test "ending a session does not say incomplete for a member that vanished" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    // 202 ends between the list and the read of its identity.
    table.unidentifiable_pid = 202;
    table.capture_error = error.ProcessNotFound;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{201});
    try std.testing.expect(!summary.incomplete);
}

test "ending a session says incomplete for a process whose session cannot be read" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    table.unreadable_pid = 202;

    // The readable member is killed. The other may be a member, but its
    // session is unknown, so it is never signalled, and the result says that
    // it may still run.
    const with_sibling = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{201});
    try std.testing.expect(with_sibling.incomplete);

    // The same when it is the only process left.
    table.reset();
    table.add(200, 200, false);
    table.add(202, 200, false);
    table.unreadable_pid = 202;
    const alone = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
    try std.testing.expectEqual(@as(usize, 0), alone.delivered);
    try std.testing.expect(alone.incomplete);
}

test "ending a session does not say incomplete for a process whose session read finds it gone" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    // 202 ends between the list and the read of its session.
    table.vanished_pid = 202;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{201});
    try std.testing.expect(!summary.incomplete);
}

test "ending a session says incomplete when the session of a process cannot be read a second time" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(202, 200, false);
    // The read after the identity fails for 202, so it is not signalled.
    // Nothing else is killed, so no second pass reads its session again.
    table.unreadable_later_pid = 202;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
    try std.testing.expect(summary.incomplete);
}

test "ending a session refuses the session this process belongs to unless it leads it" {
    const table = FakeSessionTable;
    table.reset();
    table.own_session = .{ .found = 200 };
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);

    const refused = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
    try std.testing.expectEqual(@as(usize, 0), refused.delivered);

    // An unreadable own session refuses as well, and says it is incomplete.
    table.own_session = .unavailable;
    const unknown = try endSessionWith(std.testing.allocator, 200, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
    try std.testing.expect(unknown.incomplete);

    // A process that leads the session may end it: the launcher ends its own.
    table.own_pid = 200;
    table.own_session = .{ .found = 200 };
    _ = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{ 201, 202 });

    // Init's session and a negative id are never a session to end.
    table.reset();
    table.add(2, 1, false);
    _ = try endSessionWith(std.testing.allocator, 1, table);
    _ = try endSessionWith(std.testing.allocator, 0, table);
    _ = try endSessionWith(std.testing.allocator, -1, table);
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
}

test "ending a session never signals a pid that another process took over after it was read" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.add(202, 200, false);
    table.add(203, 200, false);
    // 201 changes owner after its identity was read, and 203 before it: the
    // second read of the session and the identity at the signal catch each.
    table.reused_pid = 201;
    table.swapped_pid = 203;

    const summary = try endSessionWith(std.testing.allocator, 200, table);
    try table.expectKilled(&.{202});
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
}

test "a session is empty only when no live member is left" {
    const table = FakeSessionTable;
    table.reset();
    // The leader, this process, init, a process of another session and a
    // member that is a zombie do not count.
    table.add(1, 200, false);
    table.add(100, 200, false);
    table.add(200, 200, false);
    table.add(203, 200, true);
    table.add(300, 300, false);
    try std.testing.expect(try sessionIsEmptyWith(std.testing.allocator, 200, table));

    table.add(201, 200, false);
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, 200, table));

    // Init's session and a negative id are never empty, and nothing is signalled.
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, 1, table));
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, 0, table));
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, -1, table));
    try std.testing.expectEqual(@as(usize, 0), table.killed_count);
}

test "a session with a member whose session cannot be read is not empty" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    table.add(201, 200, false);
    table.unreadable_pid = 201;
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, 200, table));
    // Without the unreadable member the same table is empty.
    table.unreadable_pid = null;
    table.entries[1].session = 300;
    try std.testing.expect(try sessionIsEmptyWith(std.testing.allocator, 200, table));
}

test "a session is read twice before it counts as empty" {
    const table = FakeSessionTable;
    table.reset();
    table.add(200, 200, false);
    // A member that starts while the first list is read is not in that list.
    table.late_member_pid = 401;
    table.late_member_session = 200;
    table.late_member_after_list = 1;
    try std.testing.expect(!try sessionIsEmptyWith(std.testing.allocator, 200, table));
    try std.testing.expectEqual(@as(usize, 2), table.list_calls);
}

test "the process list holds this process and a child it starts" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);

    var pids: std.ArrayList(std.posix.pid_t) = .empty;
    defer pids.deinit(alloc);
    try listProcessIds(alloc, &pids);
    try std.testing.expect(std.mem.findScalar(std.posix.pid_t, pids.items, std.c.getpid()) != null);
    try std.testing.expect(std.mem.findScalar(std.posix.pid_t, pids.items, child.id.?) != null);
}

test "ending a real session leaves the leader and a setsid daemon alone" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // The leader starts a session and two children. `member` stays in it and
    // is the only holder of the pipe the test reads, so the pipe's end says
    // when it is gone. `daemon` leaves with setsid and tells the leader when
    // it has, before the leader reports.
    const script =
        \\import os, signal, sys
        \\os.setsid()
        \\ready_r, ready_w = os.pipe()
        \\member = os.fork()
        \\if member == 0:
        \\    os.close(ready_r); os.close(ready_w)
        \\    signal.alarm(30); signal.pause()
        \\    os._exit(0)
        \\daemon = os.fork()
        \\if daemon == 0:
        \\    os.setsid()
        \\    os.dup2(os.open(os.devnull, os.O_RDWR), 1)
        \\    os.write(ready_w, b"x")
        \\    signal.alarm(30); signal.pause()
        \\    os._exit(0)
        \\os.read(ready_r, 1)
        \\sys.stdout.write("%d %d\n" % (member, daemon)); sys.stdout.flush()
        \\os.close(1)
        \\signal.alarm(30); signal.pause()
    ;
    var leader = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer leader.kill(io);
    const leader_pid = leader.id.?;
    const reports = leader.stdout.?.handle;

    var line: [64]u8 = undefined;
    try waitReadable(reports, 15_000);
    const line_len = try std.posix.read(reports, &line);
    var pids = std.mem.tokenizeScalar(u8, std.mem.trim(u8, line[0..line_len], "\n"), ' ');
    const member_pid = try testing_pid.parse(pids.next().?);
    const daemon_pid = try testing_pid.parse(pids.next().?);
    const daemon_identity = (try captureSnapshot(alloc, daemon_pid)).identity;
    defer if (captureSnapshot(alloc, daemon_pid)) |now| {
        // Cleanup: the daemon may have ended already.
        if (now.identity.eql(daemon_identity)) std.posix.kill(daemon_pid, std.posix.SIG.KILL) catch {};
    } else |_| {};
    try std.testing.expectEqual(SessionState{ .found = leader_pid }, inspectSession(member_pid));
    try std.testing.expectEqual(SessionState{ .found = daemon_pid }, inspectSession(daemon_pid));

    const summary = try endSession(alloc, leader_pid);
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    // The member held the last copy of the pipe: its end arrives with its death.
    try waitReadable(reports, 15_000);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(reports, &line));
    try std.testing.expect(try processIsAlive(alloc, leader_pid));
    try std.testing.expect(try processIsAlive(alloc, daemon_pid));
}

test "a child that ended stays uncollected until its owner collects it" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "exit 7" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    const pid = child.id.?;

    try std.testing.expectEqual(ChildEnd{ .exited = 7 }, try waitUntilExitedUncollected(pid));
    // Reporting the end collected nothing: the entry is still there, and asking again says the same.
    try std.testing.expect(exitedChildIsUncollected(pid));
    try std.testing.expectEqual(ChildEnd{ .exited = 7 }, try waitUntilExitedUncollected(pid));

    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, term);
    try std.testing.expect(!exitedChildIsUncollected(pid));
    try std.testing.expectError(error.WaitForChildFailed, waitUntilExitedUncollected(pid));
}

test "a stopped child still runs and is held, and is no exited one" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) {
        // A stopped child ignores std's SIGTERM, which `kill` then waits on;
        // a child that already ended needs no SIGKILL.
        std.posix.kill(child.id.?, .KILL) catch {};
        child.kill(io);
    };
    const pid = child.id.?;

    try std.posix.kill(pid, .STOP);
    try awaitStopLanded(pid);
    try std.testing.expect(childIsRunning(pid));
    try std.testing.expect(!exitedChildIsUncollected(pid));
    try std.testing.expect(childHeldUntilCollected(pid));
}

test "a wait for a child's end goes on while the child is only stopped" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    // The child stops itself, and the helper lets it go on only once the stop
    // has landed, so the wait below begins while it is stopped or before it
    // stops, and the child always goes on.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "kill -STOP $$; exit 3" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) {
        // A stopped child ignores std's SIGTERM, which `kill` then waits on;
        // a child that already ended needs no SIGKILL.
        std.posix.kill(child.id.?, .KILL) catch {};
        child.kill(io);
    };
    const pid = child.id.?;
    const Continuer = struct {
        fn run(stopped_pid: std.posix.pid_t) void {
            awaitStopLanded(stopped_pid) catch return;
            // The child is the test's own and still stopped, so the signal
            // cannot fail; the wait's result shows whether it went on.
            std.posix.kill(stopped_pid, .CONT) catch {};
        }
    };
    const continuer = try std.Thread.spawn(.{}, Continuer.run, .{pid});
    defer continuer.join();
    try std.testing.expectEqual(ChildEnd{ .exited = 3 }, try waitUntilExitedUncollected(pid));
}

/// Blocks until a stop of `pid`, a child of this process, has landed, and
/// leaves the stop to be reported again.
fn awaitStopLanded(pid: std.posix.pid_t) !void {
    const wait_stopped: c_int = if (builtin.target.os.tag == .linux) 0x2 else 0x8;
    var info: std.c.siginfo_t = undefined;
    while (true) switch (std.c.errno(waitid(wait_for_pid, @intCast(pid), &info, wait_stopped | wait_leave_waitable))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.TestUnexpectedResult,
    };
}

test "a wait for a pid of 0 or less fails instead of waiting for another process" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expectError(error.WaitForChildFailed, waitUntilExitedUncollected(0));
    try std.testing.expectError(error.WaitForChildFailed, waitUntilExitedUncollected(-1));
    try std.testing.expectError(error.WaitForChildFailed, waitUntilExitedUncollected(std.math.minInt(std.posix.pid_t)));
}

test "a child killed by a signal is reported as signaled and stays uncollected" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    const pid = child.id.?;
    // A child that is still running is not an ended one.
    try std.testing.expect(!exitedChildIsUncollected(pid));

    try std.posix.kill(pid, std.posix.SIG.KILL);
    try std.testing.expectEqual(
        ChildEnd{ .signaled = @backingInt(std.posix.SIG.KILL) },
        try waitUntilExitedUncollected(pid),
    );
    try std.testing.expect(exitedChildIsUncollected(pid));
    _ = try child.wait(io);
    try std.testing.expect(!exitedChildIsUncollected(pid));
}

test "a real session is empty once its last member is gone" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // The leader starts a session and one member, and reports the member's
    // pid. It does not collect the member, so once the member is killed it
    // stays a zombie, and the leader says so when it sees the member ended.
    const script =
        \\import os, signal, sys
        \\os.setsid()
        \\member = os.fork()
        \\if member == 0:
        \\    os.close(1)
        \\    signal.alarm(30); signal.pause()
        \\    os._exit(0)
        \\sys.stdout.write("%d\n" % member); sys.stdout.flush()
        \\os.waitid(os.P_PID, member, os.WEXITED | os.WNOWAIT)
        \\sys.stdout.write("ended\n"); sys.stdout.flush()
        \\signal.alarm(30); signal.pause()
    ;
    var leader = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer leader.kill(io);
    const leader_pid = leader.id.?;
    const reports = leader.stdout.?.handle;
    var line: [32]u8 = undefined;
    try waitReadable(reports, 15_000);
    const line_len = try std.posix.read(reports, &line);
    const member_pid = try testing_pid.parse(line[0..line_len]);

    try std.testing.expect(!try sessionIsEmpty(alloc, leader_pid));
    try std.posix.kill(member_pid, std.posix.SIG.KILL);
    try waitReadable(reports, 15_000);
    const ended_len = try std.posix.read(reports, &line);
    try std.testing.expectEqualStrings("ended\n", line[0..ended_len]);
    // The member is a zombie now, which does not count.
    try std.testing.expect(try sessionIsEmpty(alloc, leader_pid));
}

fn waitReadable(fd: std.posix.fd_t, timeout_ms: i32) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((try std.posix.poll(&fds, timeout_ms)) == 0) return error.TestTimedOut;
}

fn captureSnapshot(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
    return switch (builtin.target.os.tag) {
        .linux => try captureLinuxSnapshot(alloc, pid),
        .macos => try captureMacOSSnapshot(pid),
        else => error.ProcessTreeUnsupported,
    };
}

const ParsedLinuxStat = struct {
    parent_pid: std.posix.pid_t,
    start_ticks: u64,
    zombie: bool,
    utime_ticks: u64,
    stime_ticks: u64,
    cutime_ticks: u64 = 0,
    cstime_ticks: u64 = 0,
};

fn linuxStatCpuTimeNs(parsed: ParsedLinuxStat, ticks_per_sec: u64) u64 {
    return linuxClockTicksToNs(
        parsed.utime_ticks +| parsed.stime_ticks +| parsed.cutime_ticks +| parsed.cstime_ticks,
        ticks_per_sec,
    );
}

/// Whether a Linux process in `state`, the state letter of its
/// `/proc/<pid>/stat`, has exited: `Z`, a zombie its parent has not reaped,
/// or `X`, one its parent is reaping now (`x` on kernels 2.6.33 to 3.13).
/// For a moment the kernel shows `X` after `Z`, so a check that took only
/// `Z` saw the process alive again. `ps -o stat=` starts with the same
/// letter, and on macOS with `Z` for a zombie.
pub fn linuxStateHasExited(state: u8) bool {
    return switch (state) {
        'Z', 'X', 'x' => true,
        else => false,
    };
}

fn parseLinuxStat(stat: []const u8) error{ProcessIdentityUnavailable}!ParsedLinuxStat {
    const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse
        return error.ProcessIdentityUnavailable;
    var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
    var field_number: usize = 3;
    var parent_pid: ?std.posix.pid_t = null;
    var zombie = false;
    var utime_ticks: u64 = 0;
    var stime_ticks: u64 = 0;
    var cutime_ticks: u64 = 0;
    var cstime_ticks: u64 = 0;
    while (fields.next()) |field| : (field_number += 1) {
        if (field_number == 3) zombie = field.len == 1 and linuxStateHasExited(field[0]);
        if (field_number == 4) {
            parent_pid = std.fmt.parseInt(std.posix.pid_t, field, 10) catch
                return error.ProcessIdentityUnavailable;
        }
        if (field_number == 14) {
            utime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 15) {
            stime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 16) {
            cutime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 17) {
            cstime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 22) {
            const start_ticks = std.fmt.parseUnsigned(u64, field, 10) catch
                return error.ProcessIdentityUnavailable;
            return .{
                .parent_pid = parent_pid orelse
                    return error.ProcessIdentityUnavailable,
                .start_ticks = start_ticks,
                .zombie = zombie,
                .utime_ticks = utime_ticks,
                .stime_ticks = stime_ticks,
                .cutime_ticks = cutime_ticks,
                .cstime_ticks = cstime_ticks,
            };
        }
    }
    return error.ProcessIdentityUnavailable;
}

fn captureLinuxSnapshot(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const path = try alloc.print("/proc/{d}/stat", .{pid});
    defer alloc.free(path);
    var file = (try openLinuxProcFile(path)) orelse return error.ProcessNotFound;
    defer file.close(io_mod.getIo());
    var buffer: [4096]u8 = undefined;
    const read_len = try readLinuxProcFile(file, &buffer);
    const parsed = try parseLinuxStat(buffer[0..read_len]);
    return .{
        .identity = .{ .linux_start_ticks = parsed.start_ticks },
        .parent_pid = parsed.parent_pid,
        .zombie = parsed.zombie,
        .cpu_time = linuxStatCpuTimeNs(parsed, linuxTicksPerSecond()),
    };
}

fn macOSActivityRawTicks(task_info: ?Darwin.ProcTaskInfo, rusage: ?Darwin.RusageInfoV2) u64 {
    const own_ticks: u64 = if (task_info) |info|
        info.pti_total_user +| info.pti_total_system
    else if (rusage) |ru|
        ru.ri_user_time +| ru.ri_system_time
    else
        0;
    const child_ticks: u64 = if (rusage) |ru|
        ru.ri_child_user_time +| ru.ri_child_system_time
    else
        0;
    return own_ticks +| child_ticks;
}

const TrackedActivityResult = union(enum) {
    alive: ActivitySample,
    keep_on_error,
    gone,
};

fn checkTrackedProcessAlive(
    alloc: Allocator,
    process: TrackedProcess,
) TrackedActivityResult {
    return checkTrackedProcessAliveWith(alloc, process, SystemSignalEffects);
}

fn checkTrackedProcessAliveWith(
    alloc: Allocator,
    process: TrackedProcess,
    comptime Effects: type,
) TrackedActivityResult {
    const snapshot = Effects.capture(alloc, process.pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    if (!process.identity.eql(snapshot.identity) or !snapshotIsAlive(snapshot)) return .gone;
    return .{ .alive = .{} };
}

test "checkTrackedProcessAlive distinguishes identity mismatch and transient read errors" {
    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                10 => .{
                    .identity = .{ .linux_start_ticks = 10 },
                    .parent_pid = 1,
                    .zombie = false,
                },
                11 => .{
                    .identity = .{ .linux_start_ticks = 999 },
                    .parent_pid = 1,
                    .zombie = false,
                },
                12 => .{
                    .identity = .{ .linux_start_ticks = 12 },
                    .parent_pid = 1,
                    .zombie = true,
                },
                13 => error.ProcessNotFound,
                14 => error.ProcessIdentityUnavailable,
                15 => error.PermissionDenied,
                else => unreachable,
            };
        }
    };

    const alloc = std.testing.allocator;
    const alive_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 10,
        .identity = .{ .linux_start_ticks = 10 },
    }, FakeEffects);
    try std.testing.expect(alive_res == .alive);

    const mismatch_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 11,
        .identity = .{ .linux_start_ticks = 11 },
    }, FakeEffects);
    try std.testing.expect(mismatch_res == .gone);

    const zombie_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 12,
        .identity = .{ .linux_start_ticks = 12 },
    }, FakeEffects);
    try std.testing.expect(zombie_res == .gone);

    const not_found_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 13,
        .identity = .{ .linux_start_ticks = 13 },
    }, FakeEffects);
    try std.testing.expect(not_found_res == .gone);

    const unavailable_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 14,
        .identity = .{ .linux_start_ticks = 14 },
    }, FakeEffects);
    try std.testing.expect(unavailable_res == .keep_on_error);

    const perm_res = checkTrackedProcessAliveWith(alloc, .{
        .pid = 15,
        .identity = .{ .linux_start_ticks = 15 },
    }, FakeEffects);
    try std.testing.expect(perm_res == .keep_on_error);
}

test "FXC-2565: pruneExited keeps entries on macOS when either prune allocation fails" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{"/usr/bin/true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const dead_pid = child.id.?;
    _ = try child.wait(io);

    const CountingScan = struct {
        var calls: usize = 0;

        fn run(tracker: *Tracker) !bool {
            calls += 1;
            return Tracker.SystemLineageScan.run(tracker);
        }
    };

    // Allocation 0 is the append, 1 is the exited snapshot, and 2 is the first
    // allocation of the lineage scan's pid list inside refreshLineageProcesses.
    for ([_]usize{ 1, 2 }) |fail_index| {
        CountingScan.calls = 0;
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        var tracker: Tracker = .{ .alloc = failing.allocator() };
        defer tracker.deinit();

        try tracker.processes.append(tracker.alloc, .{
            .pid = dead_pid,
            .identity = .{ .macos_unique_id = 1 },
        });
        tracker.pruneMacOSExitedAt(1_000, CountingScan);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
        try std.testing.expect(tracker.processes.items[0].exited);
        try std.testing.expectEqual(@as(?i64, null), tracker.last_macos_lineage_scan_ms);
        if (fail_index == 1) {
            // The exited snapshot failed first, so the lineage scan never started.
            try std.testing.expectEqual(@as(usize, 0), CountingScan.calls);
        } else {
            // The snapshot succeeded, and the scan's pid list failed.
            try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
        }
    }
}

test "pruneMacOSExitedAt bounds lineage scans to macos_lineage_prune_interval_ms and keeps exited entries until scanned" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var exited = try std.process.spawn(io, .{
        .argv = &.{"/usr/bin/true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const dead_pid = exited.id.?;
    _ = try exited.wait(io);

    var live = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer _ = live.kill(io);
    const live_snap = try captureMacOSSnapshot(live.id.?);

    const ScanState = struct {
        var calls: usize = 0;
        var adopted_pid: std.posix.pid_t = 0;
        var adopted_identity: Identity = undefined;
    };
    ScanState.calls = 0;
    ScanState.adopted_pid = live.id.?;
    ScanState.adopted_identity = live_snap.identity;

    const FakeScan = struct {
        fn run(tracker: *Tracker) !bool {
            ScanState.calls += 1;
            try tracker.processes.append(tracker.alloc, .{
                .pid = ScanState.adopted_pid,
                .identity = ScanState.adopted_identity,
            });
            return true;
        }
    };

    var tracker = try Tracker.init(alloc);
    defer tracker.deinit();

    // Seed an exited entry while inside the 250 ms cooldown: no lineage scan runs and the entry stays.
    tracker.last_macos_lineage_scan_ms = 1_000;
    try tracker.processes.append(alloc, .{
        .pid = dead_pid,
        .identity = .{ .macos_unique_id = 42 },
    });
    tracker.pruneMacOSExitedAt(1_000 + Tracker.macos_lineage_prune_interval_ms - 1, FakeScan);
    try std.testing.expectEqual(@as(usize, 0), ScanState.calls);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);

    // At the cooldown boundary, one lineage scan runs before pruning and adopted grandchildren stay.
    tracker.pruneMacOSExitedAt(1_000 + Tracker.macos_lineage_prune_interval_ms, FakeScan);
    try std.testing.expectEqual(@as(usize, 1), ScanState.calls);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expectEqual(live.id.?, tracker.processes.items[0].pid);
}

fn sampleTrackedProcessActivity(
    alloc: Allocator,
    process: TrackedProcess,
) TrackedActivityResult {
    return switch (builtin.target.os.tag) {
        .linux => sampleLinuxTrackedActivity(alloc, process.pid, process.identity),
        .macos => sampleMacOSTrackedActivity(process.pid, process.identity),
        else => .keep_on_error,
    };
}

fn sampleLinuxTrackedActivity(
    alloc: Allocator,
    pid: std.posix.pid_t,
    expected_identity: Identity,
) TrackedActivityResult {
    if (comptime builtin.target.os.tag != .linux) return .keep_on_error;
    const snapshot = captureLinuxSnapshot(alloc, pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    // Unreaped zombies keep their CPU in /proc/<pid>/stat until wait() folds it into parent cutime/cstime.
    if (!snapshot.identity.eql(expected_identity)) return .gone;
    return .{ .alive = .{
        .cpu_time = snapshot.cpu_time,
        .write_bytes = readLinuxProcIoWriteBytes(alloc, pid),
    } };
}

fn sampleProcessActivity(
    alloc: Allocator,
    pid: std.posix.pid_t,
    expected_identity: Identity,
) ActivitySample {
    return switch (builtin.target.os.tag) {
        .linux => switch (sampleLinuxTrackedActivity(alloc, pid, expected_identity)) {
            .alive => |sample| sample,
            else => .{},
        },
        .macos => switch (sampleMacOSTrackedActivity(pid, expected_identity)) {
            .alive => |sample| sample,
            else => .{},
        },
        else => .{},
    };
}

fn readLinuxProcIoWriteBytes(alloc: Allocator, pid: std.posix.pid_t) u64 {
    if (comptime builtin.target.os.tag != .linux) return 0;
    const path = alloc.print("/proc/{d}/io", .{pid}) catch return 0;
    defer alloc.free(path);
    var file = (openLinuxProcFile(path) catch return 0) orelse return 0;
    defer file.close(io_mod.getIo());
    var buffer: [1024]u8 = undefined;
    const read_len = readLinuxProcFile(file, &buffer) catch return 0;
    return parseLinuxProcIoWriteBytes(buffer[0..read_len]);
}

fn parseLinuxProcIoWriteBytes(text: []const u8) u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const prefix = "write_bytes:";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const trimmed = std.mem.trim(u8, line[prefix.len..], " \t\r");
        return std.fmt.parseUnsigned(u64, trimmed, 10) catch 0;
    }
    return 0;
}

fn linuxTicksPerSecond() u64 {
    if (comptime builtin.target.os.tag != .linux) return 100;
    const sc_clk_tck: c_int = 2;
    const hz = linuxSysconf(sc_clk_tck);
    if (hz <= 0 or hz > std.time.ns_per_s) return 100;
    return @intCast(hz);
}

extern "c" fn sysconf(name: c_int) c_long;

fn linuxSysconf(name: c_int) c_long {
    if (comptime builtin.target.os.tag != .linux) return 100;
    return sysconf(name);
}

fn linuxClockTicksToNs(ticks: u64, ticks_per_sec: u64) u64 {
    if (ticks == 0 or ticks_per_sec == 0) return 0;
    const ns: u128 = (@as(u128, ticks) * std.time.ns_per_s) / ticks_per_sec;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

fn machTicksToNs(ticks: u64, numer: u32, denom: u32) u64 {
    if (ticks == 0 or denom == 0) return 0;
    const ns: u128 = (@as(u128, ticks) * numer) / denom;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

fn sampleMacOSTrackedActivity(
    pid: std.posix.pid_t,
    expected_identity: Identity,
) TrackedActivityResult {
    if (comptime builtin.target.os.tag != .macos) return .keep_on_error;
    const snapshot = captureMacOSSnapshot(pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    if (!snapshot.identity.eql(expected_identity) or !snapshotIsAlive(snapshot)) return .gone;
    var task_info: Darwin.ProcTaskInfo = undefined;
    const task_len = darwin_pidinfo.Libc.proc_pidinfo(
        pid,
        Darwin.proc_pid_task_info,
        0,
        &task_info,
        @sizeOf(Darwin.ProcTaskInfo),
    );
    var rusage: Darwin.RusageInfoV2 = undefined;
    const has_rusage = Darwin.proc_pid_rusage(pid, Darwin.rusage_info_v2, &rusage) == 0;
    const raw_ticks = macOSActivityRawTicks(
        if (task_len == @sizeOf(Darwin.ProcTaskInfo)) task_info else null,
        if (has_rusage) rusage else null,
    );
    var timebase: std.c.mach_timebase_info_data = .{ .numer = 1, .denom = 1 };
    if (std.c.mach_timebase_info(&timebase) != 0 or timebase.denom == 0) {
        timebase = .{ .numer = 1, .denom = 1 };
    }
    const cpu_time = machTicksToNs(raw_ticks, timebase.numer, timebase.denom);
    const write_bytes: u64 = if (has_rusage) rusage.ri_diskio_byteswritten else 0;
    return .{ .alive = .{
        .cpu_time = cpu_time,
        .write_bytes = write_bytes,
    } };
}

fn readLinuxProcFile(file: std.Io.File, buffer: []u8) !usize {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    while (true) {
        const result = std.posix.system.read(file.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => {
                const read_len: usize = @intCast(result);
                if (read_len == 0) return error.ProcessNotFound;
                return read_len;
            },
            .INTR => continue,
            .SRCH => return error.ProcessNotFound,
            else => return error.ProcessIdentityUnavailable,
        }
    }
}

const SystemLibproc = struct {
    fn listGroupPids(pgid: std.posix.pid_t, buffer: []c_int) c_int {
        return Darwin.proc_listpids(
            Darwin.proc_pgrp_only,
            @intCast(pgid),
            buffer.ptr,
            @intCast(buffer.len * @sizeOf(c_int)),
        );
    }

    fn pidInfo(pid: std.posix.pid_t, flavor: c_int, buffer: []u8) darwin_pidinfo.Read {
        return darwin_pidinfo.read(darwin_pidinfo.Libc, pid, flavor, 0, buffer);
    }

    fn pidInfoArg(pid: std.posix.pid_t, flavor: c_int, arg: u64, buffer: []u8) darwin_pidinfo.Read {
        return darwin_pidinfo.read(darwin_pidinfo.Libc, pid, flavor, arg, buffer);
    }
};

/// Reads one `proc_pidinfo` flavor into `buffer`. A zero or negative return
/// says why in errno: ESRCH means the process is gone. Anything else, such as
/// EPERM for a process that a setuid program such as `sudo` owns, means it
/// exists and this user cannot read it, so it must not count as gone.
fn readPidInfo(
    comptime Libproc: type,
    pid: std.posix.pid_t,
    flavor: c_int,
    buffer: []u8,
) error{ ProcessNotFound, ProcessIdentityUnavailable }!void {
    const read = Libproc.pidInfo(pid, flavor, buffer);
    if (read.len <= 0) return switch (read.errno) {
        .SRCH => error.ProcessNotFound,
        else => error.ProcessIdentityUnavailable,
    };
    if (read.len != @as(c_int, @intCast(buffer.len))) return error.ProcessIdentityUnavailable;
}

fn captureMacOSSnapshot(pid: std.posix.pid_t) !ProcessSnapshot {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return captureMacOSSnapshotWith(SystemLibproc, pid);
}

fn captureMacOSSnapshotWith(comptime Libproc: type, pid: std.posix.pid_t) !ProcessSnapshot {
    var unique: Darwin.ProcUniqueIdentifierInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_unique_identifier_info, std.mem.asBytes(&unique));
    var info: Darwin.ProcBsdInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info));
    return .{
        .identity = .{ .macos_unique_id = unique.p_uniqueid },
        .parent_pid = @intCast(info.pbi_ppid),
        .parent_unique_id = unique.p_puniqueid,
        .started_at_us = darwinStartTimeUs(
            info.pbi_start_tvsec,
            info.pbi_start_tvusec,
        ),
        .zombie = info.pbi_status == Darwin.process_status_zombie,
    };
}

fn captureMacOSLineageSnapshotWith(
    comptime Libproc: type,
    pid: std.posix.pid_t,
    root_started_at_us: ?u64,
) !?ProcessSnapshot {
    // Check start time first (one syscall) so processes older than the root skip further probes.
    var info: Darwin.ProcBsdInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info));
    const started_at_us = darwinStartTimeUs(
        info.pbi_start_tvsec,
        info.pbi_start_tvusec,
    );
    if (!couldBelongByStart(root_started_at_us, started_at_us)) return null;
    var unique: Darwin.ProcUniqueIdentifierInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_unique_identifier_info, std.mem.asBytes(&unique));
    return .{
        .identity = .{ .macos_unique_id = unique.p_uniqueid },
        .parent_pid = @intCast(info.pbi_ppid),
        .parent_unique_id = unique.p_puniqueid,
        .started_at_us = started_at_us,
        .zombie = info.pbi_status == Darwin.process_status_zombie,
    };
}

pub fn processIsAlive(alloc: Allocator, pid: std.posix.pid_t) !bool {
    const snapshot = captureSnapshot(alloc, pid) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return snapshotIsAlive(snapshot);
}

fn snapshotIsAlive(snapshot: ProcessSnapshot) bool {
    return !snapshot.zombie;
}

/// Whether `pid` can run no more: every thread of it is stopped by a signal,
/// it has exited, or it is gone. kill(2) only queues a SIGSTOP, so a caller
/// that must know the stop has landed, before it looks at what the process
/// started, asks this.
pub fn processIsStopped(alloc: Allocator, pid: std.posix.pid_t) !bool {
    return switch (builtin.target.os.tag) {
        .linux => linuxProcessIsStopped(alloc, pid),
        .macos => macOSProcessIsStopped(pid),
        else => error.ProcessTreeUnsupported,
    };
}

fn linuxProcessIsStopped(alloc: Allocator, pid: std.posix.pid_t) !bool {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const task_path = try alloc.print("/proc/{d}/task", .{pid});
    defer alloc.free(task_path);
    var task_dir = (try openLinuxProcDir(task_path)) orelse return true;
    defer task_dir.close(io_mod.getIo());
    var tasks = task_dir.iterateAssumeFirstIteration();
    while (try tasks.next(io_mod.getIo())) |entry| {
        const tid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        const path = try alloc.print("/proc/{d}/task/{d}/stat", .{ pid, tid });
        defer alloc.free(path);
        var file = (try openLinuxProcFile(path)) orelse continue;
        defer file.close(io_mod.getIo());
        var buffer: [4096]u8 = undefined;
        const read_len = readLinuxProcFile(file, &buffer) catch |err| switch (err) {
            error.ProcessNotFound => continue,
            else => return err,
        };
        const stat = buffer[0..read_len];
        const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse return error.ProcessIdentityUnavailable;
        if (close_paren + 2 >= stat.len) return error.ProcessIdentityUnavailable;
        // T: stopped by a signal; t: stopped by a tracer; or exited.
        const state = stat[close_paren + 2];
        if (state != 'T' and state != 't' and !linuxStateHasExited(state)) return false;
    }
    return true;
}

fn macOSProcessIsStopped(pid: std.posix.pid_t) !bool {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return macOSProcessIsStoppedWith(SystemLibproc, pid);
}

fn macOSProcessIsStoppedWith(comptime Libproc: type, pid: std.posix.pid_t) !bool {
    var info: Darwin.ProcBsdInfo = undefined;
    readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info)) catch |err| {
        if (err == error.ProcessNotFound) return true;
        return err;
    };
    return info.pbi_status == Darwin.process_status_stopped or info.pbi_status == Darwin.process_status_zombie;
}

const ScriptedRead = union(enum) {
    filled,
    short,
    failed: std.c.E,
};

/// A `proc_pidinfo` that answers each flavor as the test scripted it, so the
/// zero-return cases run on every platform.
const ScriptedLibproc = struct {
    var unique: ScriptedRead = .filled;
    var bsd: ScriptedRead = .filled;

    fn reset() void {
        unique = .filled;
        bsd = .filled;
    }

    fn pidInfo(_: std.posix.pid_t, flavor: c_int, buffer: []u8) darwin_pidinfo.Read {
        @memset(buffer, 0);
        const script = if (flavor == Darwin.proc_pid_unique_identifier_info) unique else bsd;
        return switch (script) {
            .filled => .{ .len = @intCast(buffer.len), .errno = .SUCCESS },
            .short => .{ .len = @intCast(buffer.len - 1), .errno = .SUCCESS },
            .failed => |errno| .{ .len = 0, .errno = errno },
        };
    }
};

test "a proc_pidinfo read denied with EPERM is a process that cannot be read" {
    ScriptedLibproc.reset();
    ScriptedLibproc.unique = .{ .failed = .PERM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );

    ScriptedLibproc.reset();
    ScriptedLibproc.bsd = .{ .failed = .PERM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );
}

test "a proc_pidinfo read that finds no process is a process that is gone" {
    ScriptedLibproc.reset();
    ScriptedLibproc.unique = .{ .failed = .SRCH };
    try std.testing.expectError(
        error.ProcessNotFound,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );

    ScriptedLibproc.reset();
    ScriptedLibproc.bsd = .{ .failed = .SRCH };
    try std.testing.expectError(
        error.ProcessNotFound,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );
}

test "a proc_pidinfo read that fails another way or comes back short cannot be read" {
    ScriptedLibproc.reset();
    ScriptedLibproc.bsd = .{ .failed = .NOMEM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );

    ScriptedLibproc.reset();
    ScriptedLibproc.unique = .short;
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSSnapshotWith(ScriptedLibproc, 7),
    );
}

/// A libc whose calls return 0 and leave errno as the test set it, or write the
/// code the test chooses.
const ErrnoLibproc = struct {
    var errno: c_int = 0;
    var code_after_call: ?c_int = null;
    var len_after_call: c_int = 0;

    fn reset() void {
        errno = 0;
        code_after_call = null;
        len_after_call = 0;
    }

    pub fn call(_: std.posix.pid_t, _: c_int, _: u64, _: []u8) c_int {
        if (code_after_call) |code| errno = code;
        return len_after_call;
    }

    pub fn clearErrno() void {
        errno = 0;
    }

    pub fn readErrno() c_int {
        return errno;
    }
};

const ErrnoScriptedLibproc = struct {
    fn pidInfo(pid: std.posix.pid_t, flavor: c_int, buffer: []u8) darwin_pidinfo.Read {
        return darwin_pidinfo.read(ErrnoLibproc, pid, flavor, 0, buffer);
    }
};

test "a proc_pidinfo zero return does not read an errno left by an earlier call" {
    ErrnoLibproc.reset();
    ErrnoLibproc.errno = @backingInt(std.c.E.SRCH);
    var buffer: [8]u8 = undefined;
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        readPidInfo(ErrnoScriptedLibproc, 7, 3, &buffer),
    );
}

test "FXC-2431: a proc_pidinfo negative return reads its errno, so ESRCH means the process is gone" {
    ErrnoLibproc.reset();
    ErrnoLibproc.len_after_call = -1;
    ErrnoLibproc.code_after_call = @backingInt(std.c.E.SRCH);
    var buffer: [8]u8 = undefined;
    try std.testing.expectError(
        error.ProcessNotFound,
        readPidInfo(ErrnoScriptedLibproc, 7, 3, &buffer),
    );

    ErrnoLibproc.reset();
    ErrnoLibproc.len_after_call = -1;
    ErrnoLibproc.code_after_call = @backingInt(std.c.E.PERM);
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        readPidInfo(ErrnoScriptedLibproc, 7, 3, &buffer),
    );
}

test "a proc_pidinfo errno outside the range of the error enum is unknown, not a trap" {
    for ([_]c_int{ 70000, -1 }) |code| {
        ErrnoLibproc.reset();
        ErrnoLibproc.code_after_call = code;
        var buffer: [8]u8 = undefined;
        try std.testing.expectError(
            error.ProcessIdentityUnavailable,
            readPidInfo(ErrnoScriptedLibproc, 7, 3, &buffer),
        );
    }
}

/// A libc whose `fdCall` returns `len_after_call` (0 unless the test sets it)
/// and writes `code_after_call` into errno, if the test set one. Otherwise errno
/// keeps the value the test left in it.
const PipeFdLibproc = struct {
    var errno: c_int = 0;
    var code_after_call: ?c_int = null;
    var len_after_call: c_int = 0;

    fn reset() void {
        errno = 0;
        code_after_call = null;
        len_after_call = 0;
    }

    pub fn fdCall(_: std.posix.pid_t, _: std.posix.fd_t, _: c_int, _: []u8) c_int {
        if (code_after_call) |code| errno = code;
        return len_after_call;
    }

    pub fn clearErrno() void {
        errno = 0;
    }

    pub fn readErrno() c_int {
        return errno;
    }
};

test "a zero proc_pidfdinfo does not read an errno left by an earlier call" {
    PipeFdLibproc.reset();
    PipeFdLibproc.errno = @backingInt(std.c.E.SRCH);
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureDarwinPipeIdentityWith(PipeFdLibproc, 7, 3),
    );
}

test "a zero proc_pidfdinfo that reports ESRCH is a process that is gone" {
    PipeFdLibproc.reset();
    PipeFdLibproc.code_after_call = @backingInt(std.c.E.SRCH);
    try std.testing.expectError(
        error.ProcessNotFound,
        captureDarwinPipeIdentityWith(PipeFdLibproc, 7, 3),
    );
}

test "a zero proc_pidfdinfo that reports another errno is a pipe that cannot be read" {
    PipeFdLibproc.reset();
    PipeFdLibproc.code_after_call = @backingInt(std.c.E.BADF);
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureDarwinPipeIdentityWith(PipeFdLibproc, 7, 3),
    );
}

test "FXC-2495: a negative proc_pidfdinfo that reports ESRCH is a process that is gone" {
    PipeFdLibproc.reset();
    PipeFdLibproc.len_after_call = -1;
    PipeFdLibproc.code_after_call = @backingInt(std.c.E.SRCH);
    try std.testing.expectError(
        error.ProcessNotFound,
        captureDarwinPipeIdentityWith(PipeFdLibproc, 7, 3),
    );
}

test "FXC-2495: a negative proc_pidfdinfo that reports EPERM is a pipe that cannot be read" {
    PipeFdLibproc.reset();
    PipeFdLibproc.len_after_call = -1;
    PipeFdLibproc.code_after_call = @backingInt(std.c.E.PERM);
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureDarwinPipeIdentityWith(PipeFdLibproc, 7, 3),
    );
}

test "a proc_pidinfo read that fills both flavors gives a snapshot" {
    ScriptedLibproc.reset();
    const snapshot = try captureMacOSSnapshotWith(ScriptedLibproc, 7);
    try std.testing.expectEqual(Identity{ .macos_unique_id = 0 }, snapshot.identity);
    try std.testing.expect(!snapshot.zombie);
}

test "a process that is gone counts as stopped and one that cannot be read does not" {
    ScriptedLibproc.reset();
    ScriptedLibproc.bsd = .{ .failed = .SRCH };
    try std.testing.expect(try macOSProcessIsStoppedWith(ScriptedLibproc, 7));

    ScriptedLibproc.reset();
    ScriptedLibproc.bsd = .{ .failed = .PERM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProcessIsStoppedWith(ScriptedLibproc, 7),
    );

    ScriptedLibproc.reset();
    try std.testing.expect(!try macOSProcessIsStoppedWith(ScriptedLibproc, 7));
}

test "macOS reports pid 1 as unreadable to a normal user, never as gone" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    // pid 1 always exists. A macOS that lets this user read it has no denial
    // to show.
    _ = captureMacOSSnapshot(1) catch |err| {
        try std.testing.expect(err == error.ProcessIdentityUnavailable);
        return;
    };
    return error.SkipZigTest;
}

const Darwin = struct {
    // Stable libproc process-identity flavor; the SDK omits this constant from
    // its public header, but XNU defines the record as API with a fixed size.
    const proc_pid_unique_identifier_info: c_int = 17;
    const proc_pid_bsd_info: c_int = darwin_pidinfo.bsd_info_flavor;
    const proc_pid_fd_pipe_info: c_int = 6;
    const proc_pid_task_info: c_int = 4;
    const proc_pgrp_only: u32 = 2;
    const rusage_info_v2: c_int = 2;
    const process_status_stopped: u32 = 4;
    const process_status_zombie: u32 = 5;

    const ProcTaskInfo = extern struct {
        pti_virtual_size: u64,
        pti_resident_size: u64,
        pti_total_user: u64,
        pti_total_system: u64,
        pti_threads_user: u64,
        pti_threads_system: u64,
        pti_policy: i32,
        pti_faults: i32,
        pti_pageins: i32,
        pti_cow_faults: i32,
        pti_messages_sent: i32,
        pti_messages_received: i32,
        pti_syscalls_mach: i32,
        pti_syscalls_unix: i32,
        pti_csw: i32,
        pti_threadnum: i32,
        pti_numrunning: i32,
        pti_priority: i32,
    };

    const RusageInfoV2 = extern struct {
        ri_uuid: [16]u8,
        ri_user_time: u64,
        ri_system_time: u64,
        ri_pkg_idle_wkups: u64,
        ri_interrupt_wkups: u64,
        ri_pageins: u64,
        ri_wired_size: u64,
        ri_resident_size: u64,
        ri_phys_footprint: u64,
        ri_proc_start_abstime: u64,
        ri_proc_exit_abstime: u64,
        ri_child_user_time: u64,
        ri_child_system_time: u64,
        ri_child_pkg_idle_wkups: u64,
        ri_child_interrupt_wkups: u64,
        ri_child_pageins: u64,
        ri_child_elapsed_abstime: u64,
        ri_diskio_bytesread: u64,
        ri_diskio_byteswritten: u64,
    };

    const ProcFileInfo = extern struct {
        fi_openflags: u32,
        fi_status: u32,
        fi_offset: i64,
        fi_type: i32,
        fi_guardflags: u32,
    };

    const VinfoStat = extern struct {
        vst_dev: u32,
        vst_mode: u16,
        vst_nlink: u16,
        vst_ino: u64,
        vst_uid: u32,
        vst_gid: u32,
        vst_atime: i64,
        vst_atimensec: i64,
        vst_mtime: i64,
        vst_mtimensec: i64,
        vst_ctime: i64,
        vst_ctimensec: i64,
        vst_birthtime: i64,
        vst_birthtimensec: i64,
        vst_size: i64,
        vst_blocks: i64,
        vst_blksize: i32,
        vst_flags: u32,
        vst_gen: u32,
        vst_rdev: u32,
        vst_qspare: [2]i64,
    };

    const PipeInfo = extern struct {
        pipe_stat: VinfoStat,
        pipe_handle: u64,
        pipe_peerhandle: u64,
        pipe_status: i32,
        rfu_1: i32,
    };

    const PipeFdInfo = extern struct {
        pfi: ProcFileInfo,
        pipeinfo: PipeInfo,
    };

    const ProcUniqueIdentifierInfo = extern struct {
        p_uuid: [16]u8,
        p_uniqueid: u64,
        p_puniqueid: u64,
        p_idversion: i32,
        p_orig_ppidversion: i32,
        p_reserve2: u64,
        p_reserve3: u64,
    };

    const ProcBsdInfo = darwin_pidinfo.BsdInfo;

    extern "c" fn proc_listchildpids(
        ppid: c_int,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_listallpids(
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_listpids(
        @"type": u32,
        typeinfo: u32,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_pid_rusage(
        pid: c_int,
        flavor: c_int,
        buffer: *anyopaque,
    ) c_int;
};

test "tracked identity distinguishes process instances" {
    const linux = Identity{ .linux_start_ticks = 42 };
    try std.testing.expect(linux.eql(.{ .linux_start_ticks = 42 }));
    try std.testing.expect(!linux.eql(.{ .linux_start_ticks = 43 }));
    try std.testing.expect(!linux.eql(.{ .macos_unique_id = 42 }));
}

test "zombie snapshots are terminal process state" {
    const live = ProcessSnapshot{
        .identity = .{ .linux_start_ticks = 1 },
        .parent_pid = 1,
    };
    var zombie = live;
    zombie.zombie = true;
    try std.testing.expect(snapshotIsAlive(live));
    try std.testing.expect(!snapshotIsAlive(zombie));
}

/// Answers waitpid as a kernel would for the pids it knows, and records each
/// pid it was asked about.
const FakeReapWaiter = struct {
    exited_pid: std.posix.pid_t,
    running_pid: std.posix.pid_t,
    asked: [8]std.posix.pid_t = undefined,
    asked_count: usize = 0,

    pub fn waitpid(self: *FakeReapWaiter, pid: std.posix.pid_t, status: *c_int) child_wait.WaitpidResult {
        self.asked[self.asked_count] = pid;
        self.asked_count += 1;
        status.* = 0;
        if (pid == self.exited_pid) return .{ .waited = pid, .err = .SUCCESS };
        if (pid == self.running_pid) return .{ .waited = 0, .err = .SUCCESS };
        return .{ .waited = -1, .err = .CHILD };
    }
};

test "reapExitedChildren reaps only an exited child, never the root or the target, and drops it at once" {
    const alloc = std.testing.allocator;
    var tracker = try Tracker.init(alloc);
    defer tracker.deinit();
    const identity: Identity = .{ .linux_start_ticks = 1 };
    tracker.root = .{ .pid = 100, .identity = identity };
    // The root and the target are listed too, so the test shows the reap
    // skips them even when they are in the list.
    try tracker.processes.appendSlice(alloc, &.{
        .{ .pid = 100, .identity = identity },
        .{ .pid = 200, .identity = identity },
        .{ .pid = 301, .identity = identity },
        .{ .pid = 302, .identity = identity },
        .{ .pid = 303, .identity = identity },
        .{ .pid = 0, .identity = identity },
    });
    var waiter: FakeReapWaiter = .{ .exited_pid = 301, .running_pid = 302 };

    try std.testing.expectEqual(@as(usize, 1), tracker.reapExitedChildrenWith(200, &waiter));

    try std.testing.expectEqualSlices(
        std.posix.pid_t,
        &.{ 301, 302, 303 },
        waiter.asked[0..waiter.asked_count],
    );
    var left: [6]std.posix.pid_t = undefined;
    for (tracker.processes.items, 0..) |process, index| left[index] = process.pid;
    try std.testing.expectEqualSlices(
        std.posix.pid_t,
        &.{ 100, 200, 302, 303, 0 },
        left[0..tracker.processes.items.len],
    );
}

test "Darwin witness scan excludes processes older than command root" {
    try std.testing.expect(couldBelongByStart(null, null));
    try std.testing.expect(!couldBelongByStart(100, null));
    try std.testing.expect(!couldBelongByStart(100, 99));
    try std.testing.expect(couldBelongByStart(100, 100));
    try std.testing.expect(couldBelongByStart(100, 101));
    try std.testing.expectEqual(@as(u64, 2_000_003), darwinStartTimeUs(2, 3));
    try std.testing.expectEqual(
        std.math.maxInt(u64),
        darwinStartTimeUs(std.math.maxInt(u64), 1),
    );
}

test "compareActivity reports cpu, writes, both, or neither" {
    const unit = std.time.ns_per_ms;
    try std.testing.expectEqual(
        ActivityGrowth{},
        compareActivity(.{ .cpu_time = 10 * unit, .write_bytes = 4096 }, .{ .cpu_time = 10 * unit, .write_bytes = 4096 }),
    );
    try std.testing.expectEqual(
        ActivityGrowth{},
        compareActivity(.{ .cpu_time = 10 * unit, .write_bytes = 4096 }, .{ .cpu_time = 5 * unit, .write_bytes = 0 }),
    );
    try std.testing.expectEqual(
        ActivityGrowth{ .cpu = true, .writes = false },
        compareActivity(.{ .cpu_time = 10 * unit, .write_bytes = 4096 }, .{ .cpu_time = 20 * unit, .write_bytes = 4096 }),
    );
    try std.testing.expectEqual(
        ActivityGrowth{ .cpu = false, .writes = true },
        compareActivity(.{ .cpu_time = 10 * unit, .write_bytes = 4096 }, .{ .cpu_time = 10 * unit, .write_bytes = 8192 }),
    );
    try std.testing.expectEqual(
        ActivityGrowth{ .cpu = true, .writes = true },
        compareActivity(.{ .cpu_time = 10 * unit, .write_bytes = 4096 }, .{ .cpu_time = 25 * unit, .write_bytes = 8192 }),
    );
}

test "compareActivity ignores sub-threshold CPU growth and counts growth at the minimum" {
    const base: ActivitySample = .{ .cpu_time = 100 * std.time.ns_per_ms, .write_bytes = 4096 };
    try std.testing.expectEqual(
        ActivityGrowth{},
        compareActivity(base, .{ .cpu_time = base.cpu_time + min_cpu_growth_ns - 1, .write_bytes = 4096 }),
    );
    try std.testing.expectEqual(
        ActivityGrowth{ .cpu = true, .writes = false },
        compareActivity(base, .{ .cpu_time = base.cpu_time + min_cpu_growth_ns, .write_bytes = 4096 }),
    );
    try std.testing.expectEqual(@as(u64, 10_000_000), linuxClockTicksToNs(1, 100));
    try std.testing.expectEqual(@as(u64, 10_000_000), machTicksToNs(240_000, 125, 3));
    try std.testing.expect(machTicksToNs(35_000, 125, 3) < min_cpu_growth_ns);
}

test "linux proc io write_bytes parser reads write_bytes and ignores missing or malformed text" {
    try std.testing.expectEqual(@as(u64, 16384), parseLinuxProcIoWriteBytes("rchar: 100\nwchar: 200\nwrite_bytes: 16384\ncancelled_write_bytes: 0\n"));
    try std.testing.expectEqual(@as(u64, 0), parseLinuxProcIoWriteBytes("rchar: 100\nwchar: 200\n"));
    try std.testing.expectEqual(@as(u64, 0), parseLinuxProcIoWriteBytes("write_bytes: not-a-number\n"));
    try std.testing.expectEqual(@as(u64, 0), parseLinuxProcIoWriteBytes(""));
}

test "Darwin activity structs match macOS ABI sizes and self sample" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(Darwin.ProcTaskInfo));
    try std.testing.expectEqual(@as(usize, 160), @sizeOf(Darwin.RusageInfoV2));
    var tracker = try Tracker.init(std.testing.allocator);
    defer tracker.deinit();
    var busy: u64 = 0;
    for (0..50_000) |i| busy +%= i;
    std.mem.doNotOptimizeAway(busy);
    const sample = tracker.sampleActivity(std.c.getpid(), true);
    try std.testing.expect(sample.cpu_time > 0);
}

test "activity sample grows for a busy or writing child and stays flat for a sleeping child" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;

    // Sleeping child: wait for ready byte so shell startup is done, sample
    // before and after the CPU-busy child runs, with no sleep in the test.
    var sleepy = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "printf R; exec sleep 30" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        _ = sleepy.kill(io);
    }
    var ready: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try sleepy.stdout.?.readStreaming(io, &.{&ready}));
    var sleepy_tracker = try Tracker.init(std.testing.allocator);
    defer sleepy_tracker.deinit();
    // Wait until exec + dyld finish and two consecutive samples match before taking s1.
    var s1 = sleepy_tracker.sampleActivity(sleepy.id.?, true);
    var settled = false;
    const settle_deadline_ms = io_mod.milliTimestamp() + 2_000;
    while (io_mod.milliTimestamp() < settle_deadline_ms) {
        const next = sleepy_tracker.sampleActivity(sleepy.id.?, true);
        if (std.meta.eql(s1, next)) {
            s1 = next;
            settled = true;
            break;
        }
        s1 = next;
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    try std.testing.expect(settled);

    // CPU-busy child: wait until cpu_time grows (bounded).
    {
        var busy = try std.process.spawn(io, .{
            .argv = &.{ "sh", "-c", "while :; do :; done" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer {
            _ = busy.kill(io);
        }
        var tracker = try Tracker.init(std.testing.allocator);
        defer tracker.deinit();
        const baseline = tracker.sampleActivity(busy.id.?, true);
        var grew = false;
        const deadline_ms = io_mod.milliTimestamp() + 2_000;
        while (io_mod.milliTimestamp() < deadline_ms) {
            const next = tracker.sampleActivity(busy.id.?, true);
            if (compareActivity(baseline, next).cpu) {
                grew = true;
                break;
            }
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        try std.testing.expect(grew);
    }

    const s2 = sleepy_tracker.sampleActivity(sleepy.id.?, true);
    try std.testing.expectEqual(ActivityGrowth{}, compareActivity(s1, s2));

    // Writing child (Linux /proc/<pid>/io write_bytes): wait on pipe signal before and after synced write.
    if (comptime builtin.target.os.tag == .linux) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const out_path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
        defer std.testing.allocator.free(out_path);
        const target_file = try std.testing.allocator.print("{s}/io_test.bin", .{out_path});
        defer std.testing.allocator.free(target_file);
        const script = try std.testing.allocator.print(
            "import os,sys\nf=open({f},'wb',buffering=0)\nsys.stdout.write('R');sys.stdout.flush()\nsys.stdin.read(1)\nf.write(b'x'*65536)\nos.fsync(f.fileno())\nsys.stdout.write('W');sys.stdout.flush()\nsys.stdin.read(1)\n",
            .{std.json.fmt(target_file, .{})},
        );
        defer std.testing.allocator.free(script);
        var writer_child = try std.process.spawn(io, .{
            .argv = &.{ "python3", "-c", script },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer {
            if (writer_child.stdin) |in_pipe| {
                in_pipe.close(io);
                writer_child.stdin = null;
            }
            _ = writer_child.kill(io);
        }
        var sig: [1]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), try writer_child.stdout.?.readStreaming(io, &.{&sig}));
        var tracker = try Tracker.init(std.testing.allocator);
        defer tracker.deinit();
        const before = tracker.sampleActivity(writer_child.id.?, true);
        try writer_child.stdin.?.writeStreamingAll(io, "G");
        try std.testing.expectEqual(@as(usize, 1), try writer_child.stdout.?.readStreaming(io, &.{&sig}));
        const after = tracker.sampleActivity(writer_child.id.?, true);
        try std.testing.expect(compareActivity(before, after).writes);
    }
}

test "parseLinuxStat handles process names with closing parens and spaces" {
    const stat = "42 ((a) b c)) S 7 42 42 0 -1 4194304 1 0 0 0 11 22 0 0 20 0 1 0 98765 0 0";
    const parsed = try parseLinuxStat(stat);
    try std.testing.expectEqual(@as(std.posix.pid_t, 7), parsed.parent_pid);
    try std.testing.expectEqual(false, parsed.zombie);
    try std.testing.expectEqual(@as(u64, 11), parsed.utime_ticks);
    try std.testing.expectEqual(@as(u64, 22), parsed.stime_ticks);
    try std.testing.expectEqual(@as(u64, 98765), parsed.start_ticks);

    const zombie_stat = "9 (a ) b) Z 1 9 9 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 555";
    const zombie_parsed = try parseLinuxStat(zombie_stat);
    try std.testing.expectEqual(true, zombie_parsed.zombie);
    try std.testing.expectEqual(@as(std.posix.pid_t, 1), zombie_parsed.parent_pid);
    try std.testing.expectEqual(@as(u64, 555), zombie_parsed.start_ticks);
}

test "parseLinuxStat counts a process its parent is reaping as exited, and a stopped one as alive" {
    // From #5297's deep review: the kernel shows X for a moment after Z while
    // the parent reaps the zombie, and the stat read only Z as exited, so a
    // check right after a Z saw the process alive again.
    for ([_]struct { state: u8, exited: bool }{
        .{ .state = 'Z', .exited = true },
        .{ .state = 'X', .exited = true },
        .{ .state = 'x', .exited = true },
        // Stopped by a signal or a tracer, it can go on, so it is alive.
        .{ .state = 'T', .exited = false },
        .{ .state = 't', .exited = false },
        .{ .state = 'R', .exited = false },
        .{ .state = 'S', .exited = false },
        .{ .state = 'D', .exited = false },
        .{ .state = 'I', .exited = false },
    }) |case| {
        errdefer std.debug.print("state {c}\n", .{case.state});
        var stat_buf: [96]u8 = undefined;
        const stat = try std.mem.print(&stat_buf, "9 (worker) {c} 1 9 9 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 555", .{case.state});
        try std.testing.expectEqual(case.exited, (try parseLinuxStat(stat)).zombie);
    }
}

test "parseLinuxStat rejects short lines and missing close paren" {
    try std.testing.expectError(error.ProcessIdentityUnavailable, parseLinuxStat(""));
    try std.testing.expectError(error.ProcessIdentityUnavailable, parseLinuxStat("42 (proc S 7 42"));
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        parseLinuxStat("42 (proc) S 7 42 42 0 -1 0 0 0 0 0 11 22 0 0 20 0 1 0"),
    );
}

test "parseLinuxStat rejects invalid required numbers and zeros invalid cpu ticks" {
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        parseLinuxStat("42 (proc) S not_a_pid 42 42 0 -1 0 0 0 0 0 11 22 0 0 20 0 1 0 98765"),
    );
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        parseLinuxStat("42 (proc) S 7 42 42 0 -1 0 0 0 0 0 11 22 0 0 20 0 1 0 bad_start"),
    );
    const bad_ticks = try parseLinuxStat("42 (proc) S 7 42 42 0 -1 0 0 0 0 0 nope bad 0 0 20 0 1 0 98765");
    try std.testing.expectEqual(@as(std.posix.pid_t, 7), bad_ticks.parent_pid);
    try std.testing.expectEqual(@as(u64, 0), bad_ticks.utime_ticks);
    try std.testing.expectEqual(@as(u64, 0), bad_ticks.stime_ticks);
    try std.testing.expectEqual(@as(u64, 98765), bad_ticks.start_ticks);
}

/// The most bytes of an input that `fuzzLinuxProcParsers` reads. A saved input past it
/// reads as empty.
const linux_proc_parse_buffer_bytes = 4096;

fn fuzzLinuxProcParsers(_: void, smith: *std.testing.Smith) !void {
    var buf: [linux_proc_parse_buffer_bytes]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    if (parseLinuxStat(input)) |parsed| {
        const close_paren = std.mem.findScalarLast(u8, input, ')') orelse
            return error.TestExpectedEqual;
        var fields = std.mem.tokenizeScalar(u8, input[close_paren + 1 ..], ' ');
        const f3 = fields.next() orelse return error.TestExpectedEqual;
        const f4 = fields.next() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(f3.len == 1 and std.mem.findScalar(u8, "ZXx", f3[0]) != null, parsed.zombie);
        try std.testing.expectEqual(try std.fmt.parseInt(std.posix.pid_t, f4, 10), parsed.parent_pid);
    } else |err| {
        try std.testing.expectEqual(error.ProcessIdentityUnavailable, err);
    }

    const write_bytes = parseLinuxProcIoWriteBytes(input);
    if (std.mem.find(u8, input, "write_bytes:") == null) {
        try std.testing.expectEqual(@as(u64, 0), write_bytes);
    }
}

test "Linux /proc stat and io write_bytes parsers stay bounded and valid on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzLinuxProcParsers, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "42 ((a) b c)) S 7 42 42 0 -1 4194304 1 0 0 0 11 22 0 0 20 0 1 0 98765 0 0",
            "9 (a ) b) Z 1 9 9 0 -1 0 0 0 0 0 nope bad 0 0 20 0 1 0 555",
            "rchar: 100\nwrite_bytes: 4096\n",
            "write_bytes: not_a_number\n",
        }) ++ @import("fuzz_corpus").linux_proc_parse.*),
    });
}

test "every saved input of the linux_proc_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").linux_proc_parse, linux_proc_parse_buffer_bytes);
}

test "parseLinuxStat includes waited-for child cutime and cstime in cpu_time" {
    const stat = "42 ((a) b c)) S 7 42 42 0 -1 4194304 1 0 0 0 11 22 33 44 20 0 1 0 98765 0 0";
    const parsed = try parseLinuxStat(stat);
    try std.testing.expectEqual(@as(u64, 33), parsed.cutime_ticks);
    try std.testing.expectEqual(@as(u64, 44), parsed.cstime_ticks);
    try std.testing.expectEqual(@as(u64, 1_100_000_000), linuxStatCpuTimeNs(parsed, 100));
}

test "macOSActivityRawTicks includes waited-for child rusage times" {
    var task_info = std.mem.zeroes(Darwin.ProcTaskInfo);
    task_info.pti_total_user = 120;
    task_info.pti_total_system = 180;
    var rusage = std.mem.zeroes(Darwin.RusageInfoV2);
    rusage.ri_user_time = 100;
    rusage.ri_system_time = 50;
    rusage.ri_child_user_time = 450;
    rusage.ri_child_system_time = 250;
    try std.testing.expectEqual(@as(u64, 1000), macOSActivityRawTicks(task_info, rusage));
    try std.testing.expectEqual(@as(u64, 850), macOSActivityRawTicks(null, rusage));
}

test "Tracker prunes exited short-lived children across sampleActivity calls while keeping root" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var parent = try std.process.spawn(io, .{
        .argv = &.{
            "sh",
            "-c",
            "i=0; while [ \"$i\" -lt 30 ]; do sh -c 'printf C; exec sleep 30' </dev/null & cpid=$!; read ack; kill \"$cpid\" 2>/dev/null || true; wait \"$cpid\" 2>/dev/null || true; printf D; i=$((i+1)); done",
        },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        if (parent.stdin) |in_pipe| {
            in_pipe.close(io);
            parent.stdin = null;
        }
        _ = parent.kill(io);
    }

    var tracker = try Tracker.init(std.testing.allocator);
    defer tracker.deinit();

    var byte: [1]u8 = undefined;
    for (0..30) |_| {
        try std.testing.expectEqual(@as(usize, 1), try parent.stdout.?.readStreaming(io, &.{&byte}));
        try std.testing.expectEqual(@as(u8, 'C'), byte[0]);
        _ = tracker.sampleActivity(parent.id.?, true);
        try std.testing.expect(tracker.processes.items.len >= 1);
        try parent.stdin.?.writeStreamingAll(io, "\n");
        try std.testing.expectEqual(@as(usize, 1), try parent.stdout.?.readStreaming(io, &.{&byte}));
        try std.testing.expectEqual(@as(u8, 'D'), byte[0]);
    }
    _ = tracker.sampleActivity(parent.id.?, true);
    try std.testing.expect(tracker.root != null);
    try std.testing.expectEqual(parent.id.?, tracker.root.?.pid);
    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
}

test "Linux sampleActivity keeps unreaped zombie child CPU with a busy sibling" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const script =
        \\import os, signal, sys, time
        \\r1, w1 = os.pipe()
        \\r2, w2 = os.pipe()
        \\p1 = os.fork()
        \\if p1 == 0:
        \\    os.close(w1); os.close(r2)
        \\    x = 0
        \\    t0 = time.process_time()
        \\    while time.process_time() - t0 < 0.15:
        \\        x = (x + 1) & 0xFFFF
        \\    os.write(w2, b"1")
        \\    os.read(r1, 1)
        \\    os._exit(0)
        \\os.close(r1); os.close(w2)
        \\p2 = os.fork()
        \\if p2 == 0:
        \\    os.close(w1); os.close(r2)
        \\    signal.alarm(30)
        \\    while True:
        \\        pass
        \\os.read(r2, 1)
        \\sys.stdout.write(f"{p1} {p2}\n")
        \\sys.stdout.flush()
        \\sys.stdin.readline()
        \\os.write(w1, b"x")
        \\while True:
        \\    with open(f"/proc/{p1}/stat") as f:
        \\        st = f.read().rsplit(")", 1)[1].split()[0]
        \\    if st == "Z":
        \\        break
        \\sys.stdout.write("Z\n")
        \\sys.stdout.flush()
        \\sys.stdin.readline()
        \\os.waitpid(p1, 0)
        \\sys.stdout.write("R\n")
        \\sys.stdout.flush()
        \\sys.stdin.readline()
    ;
    var parent = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var tracker = try Tracker.init(alloc);
    defer tracker.deinit();
    defer {
        if (parent.stdin) |in_pipe| {
            in_pipe.close(io);
            parent.stdin = null;
        }
        _ = tracker.signalAll(std.posix.SIG.KILL);
        _ = parent.kill(io);
    }

    var line_buf: [64]u8 = undefined;
    var filled: usize = 0;
    while (filled < line_buf.len) {
        const n = try parent.stdout.?.readStreaming(io, &.{line_buf[filled .. filled + 1]});
        if (n == 0) return error.TestUnexpectedResult;
        filled += 1;
        if (line_buf[filled - 1] == '\n') break;
    }
    var parts = std.mem.tokenizeAny(u8, line_buf[0..filled], " \r\n");
    const p1_pid = try testing_pid.parse(parts.next().?);
    _ = try testing_pid.parse(parts.next().?);

    const s1 = tracker.sampleActivity(parent.id.?, true);
    try std.testing.expect(s1.cpu_time > 0);

    try parent.stdin.?.writeStreamingAll(io, "\n");
    var marker: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try parent.stdout.?.readStreaming(io, &.{&marker}));
    try std.testing.expectEqualStrings("Z\n", &marker);
    try std.testing.expect(!try processIsAlive(alloc, p1_pid));

    const s2 = tracker.sampleActivity(parent.id.?, true);
    try std.testing.expect(s2.cpu_time >= s1.cpu_time);

    try parent.stdin.?.writeStreamingAll(io, "\n");
    try std.testing.expectEqual(@as(usize, 2), try parent.stdout.?.readStreaming(io, &.{&marker}));
    try std.testing.expectEqualStrings("R\n", &marker);

    const s3 = tracker.sampleActivity(parent.id.?, true);
    try std.testing.expect(s3.cpu_time >= s2.cpu_time);
    for (tracker.processes.items) |proc| {
        try std.testing.expect(proc.pid != p1_pid);
    }
}

test "FXC-2312 T1: pruneMacOSExitedAt keeps exited parent and cooldown state when Effects.list fails with ProcessTreeInspectionFailed" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var exited = try std.process.spawn(io, .{
        .argv = &.{"true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const dead_pid = exited.id.?;
    _ = try exited.wait(io);

    const FakeEffects = struct {
        var list_fails: bool = true;

        fn lineageScanSupported() bool {
            return true;
        }

        fn ownPid() std.posix.pid_t {
            return 9999;
        }

        fn list(list_alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
            if (list_fails) return error.ProcessTreeInspectionFailed;
            try out.append(list_alloc, 7001);
        }

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                7001 => .{
                    .identity = .{ .macos_unique_id = 7001 },
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 100,
                },
                else => error.ProcessNotFound,
            };
        }
    };
    const FakeScan = struct {
        fn run(tracker: *Tracker) !bool {
            return tracker.refreshLineageProcessesWith(FakeEffects);
        }
    };

    FakeEffects.list_fails = true;
    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();

    tracker.last_macos_lineage_scan_ms = 1_000;
    try tracker.processes.append(alloc, .{
        .pid = dead_pid,
        .identity = .{ .macos_unique_id = 42 },
    });

    const scan_now = 1_000 + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(scan_now, FakeScan);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expectEqual(@as(?i64, 1_000), tracker.last_macos_lineage_scan_ms);
    try std.testing.expect(tracker.macos_exited_unscanned);

    // Once list succeeds, the exited parent's macos_unique_id adopts the grandchild before pruning.
    FakeEffects.list_fails = false;
    tracker.pruneMacOSExitedAt(scan_now, FakeScan);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expectEqual(@as(std.posix.pid_t, 7001), tracker.processes.items[0].pid);
    try std.testing.expect(!tracker.processes.items[0].exited);
    try std.testing.expectEqual(@as(?i64, scan_now), tracker.last_macos_lineage_scan_ms);
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2312 T2: PID reuse over an exited parent keeps tombstone macos_unique_id and appends new entry" {
    const alloc = std.testing.allocator;

    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                50 => .{
                    .identity = .{ .macos_unique_id = 99 },
                    .parent_pid = 1,
                    .parent_unique_id = 1,
                    .started_at_us = 200,
                },
                51 => .{
                    .identity = .{ .macos_unique_id = 51 },
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 210,
                },
                60 => .{
                    .identity = .{ .macos_unique_id = 105 },
                    .parent_pid = 1,
                    .parent_unique_id = 55,
                    .started_at_us = 220,
                },
                61 => .{
                    .identity = .{ .macos_unique_id = 55 },
                    .parent_pid = 1,
                    .parent_unique_id = 55,
                    .started_at_us = 225,
                },
                62 => .{
                    .identity = .{ .macos_unique_id = 162 },
                    .parent_pid = 1,
                    .parent_unique_id = 55,
                    .started_at_us = 230,
                },
                else => error.ProcessNotFound,
            };
        }
    };

    // 1. trackChildWith preserves the exited tombstone and adopts via its macos_unique_id.
    {
        var tracker = Tracker{ .alloc = alloc };
        defer tracker.deinit();
        try tracker.processes.append(alloc, .{
            .pid = 50,
            .identity = .{ .macos_unique_id = 42 },
            .exited = true,
        });

        try tracker.trackChildWith(50, 1, FakeEffects);
        try std.testing.expect(tracker.containsMacOSUniqueId(42));
        try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
        try std.testing.expect(tracker.processes.items[0].exited);
        try std.testing.expectEqual(@as(u64, 42), tracker.processes.items[0].identity.macos_unique_id);
        try std.testing.expect(!tracker.processes.items[1].exited);
        try std.testing.expectEqual(@as(u64, 99), tracker.processes.items[1].identity.macos_unique_id);
        try std.testing.expectEqual(@as(usize, 1), tracker.activeProcessCount());

        try std.testing.expect(try tracker.trackLineageProcessWith(51, FakeEffects));
        try std.testing.expectEqual(@as(usize, 3), tracker.processes.items.len);
    }

    // 2. trackLineageProcessWith keeps exited tombstone on different identity, and still returns false on same pid+identity.
    {
        var tracker = Tracker{ .alloc = alloc };
        defer tracker.deinit();
        try tracker.processes.append(alloc, .{
            .pid = 61,
            .identity = .{ .macos_unique_id = 55 },
            .exited = true,
        });
        try std.testing.expectEqual(false, try tracker.trackLineageProcessWith(61, FakeEffects));

        try tracker.processes.append(alloc, .{
            .pid = 60,
            .identity = .{ .macos_unique_id = 56 },
            .exited = true,
        });
        try std.testing.expect(try tracker.trackLineageProcessWith(60, FakeEffects));
        try std.testing.expect(tracker.containsMacOSUniqueId(55));
        try std.testing.expectEqual(@as(usize, 3), tracker.processes.items.len);
        try std.testing.expect(tracker.processes.items[0].exited);
        try std.testing.expectEqual(@as(u64, 55), tracker.processes.items[0].identity.macos_unique_id);
        try std.testing.expect(tracker.processes.items[1].exited);
        try std.testing.expectEqual(@as(u64, 56), tracker.processes.items[1].identity.macos_unique_id);
        try std.testing.expect(!tracker.processes.items[2].exited);
        try std.testing.expectEqual(@as(u64, 105), tracker.processes.items[2].identity.macos_unique_id);

        try std.testing.expect(try tracker.trackLineageProcessWith(62, FakeEffects));
        try std.testing.expectEqual(@as(usize, 4), tracker.processes.items.len);
    }
}

test "FXC-2312 T3: stopProcessesWith and signalProcessesOnceWith skip exited entries without capturing or marking incomplete" {
    const alloc = std.testing.allocator;

    const FakeEffects = struct {
        var capture_calls: usize = 0;
        var exited_capture_calls: usize = 0;

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            capture_calls += 1;
            if (pid == 71) {
                exited_capture_calls += 1;
                return error.PermissionDenied;
            }
            return switch (pid) {
                72 => .{
                    .identity = .{ .linux_start_ticks = 72 },
                    .parent_pid = 1,
                },
                else => error.ProcessNotFound,
            };
        }

        fn processGroup(_: std.posix.pid_t) ProcessGroupState {
            return .{ .found = 72 };
        }

        fn send(_: std.posix.pid_t, _: std.posix.SIG) std.posix.KillError!void {}
    };

    FakeEffects.capture_calls = 0;
    FakeEffects.exited_capture_calls = 0;
    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 71,
        .identity = .{ .macos_unique_id = 42 },
        .exited = true,
    });
    try tracker.processes.append(alloc, .{
        .pid = 72,
        .identity = .{ .linux_start_ticks = 72 },
    });

    tracker.stopProcessesWith(null, FakeEffects);
    try std.testing.expectEqual(@as(usize, 0), FakeEffects.exited_capture_calls);
    try std.testing.expectEqual(@as(usize, 1), FakeEffects.capture_calls);

    const summary = tracker.signalProcessesOnceWith(std.posix.SIG.KILL, null, FakeEffects);
    try std.testing.expectEqual(@as(usize, 0), FakeEffects.exited_capture_calls);
    try std.testing.expectEqual(@as(usize, 2), FakeEffects.capture_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    try std.testing.expect(!summary.incomplete);
}

test "FXC-2437: a reused pid over an unmarked macOS entry keeps the old unique id for the next scan in trackChildWith" {
    const alloc = std.testing.allocator;

    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                90 => .{
                    .identity = .{ .macos_unique_id = 99 },
                    .parent_pid = 1,
                    .parent_unique_id = 1,
                    .started_at_us = 300,
                },
                else => error.ProcessNotFound,
            };
        }
    };

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 90,
        .identity = .{ .macos_unique_id = 42 },
    });

    try tracker.trackChildWith(90, 1, FakeEffects);

    try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expectEqual(@as(u64, 42), tracker.processes.items[0].identity.macos_unique_id);
    try std.testing.expect(tracker.macos_exited_unscanned);
    try std.testing.expect(!tracker.processes.items[1].exited);
    try std.testing.expectEqual(@as(u64, 99), tracker.processes.items[1].identity.macos_unique_id);
    try std.testing.expect(tracker.containsMacOSUniqueId(42));
}

test "FXC-2437: a reused pid over an unmarked macOS entry keeps the old unique id for the next scan in trackLineageProcessWith" {
    const alloc = std.testing.allocator;

    const FakeEffects = struct {
        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            return switch (pid) {
                91 => .{
                    .identity = .{ .macos_unique_id = 99 },
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 300,
                },
                else => error.ProcessNotFound,
            };
        }
    };

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 91,
        .identity = .{ .macos_unique_id = 42 },
    });

    try std.testing.expect(try tracker.trackLineageProcessWith(91, FakeEffects));

    try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expectEqual(@as(u64, 42), tracker.processes.items[0].identity.macos_unique_id);
    try std.testing.expect(tracker.macos_exited_unscanned);
    try std.testing.expect(!tracker.processes.items[1].exited);
    try std.testing.expectEqual(@as(u64, 99), tracker.processes.items[1].identity.macos_unique_id);
    try std.testing.expect(tracker.containsMacOSUniqueId(42));
}

test "FXC-2437: a shared pid keeps its exited tombstone until a scan, and a kill reaches the live entry once" {
    const alloc = std.testing.allocator;
    const own_pid = std.c.getpid();
    const real = try captureSnapshot(alloc, own_pid);

    const FakeEffects = struct {
        var live_pid: std.posix.pid_t = 0;
        var live: ProcessSnapshot = undefined;
        var kill_count: usize = 0;

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            if (pid != live_pid) return error.ProcessNotFound;
            return live;
        }

        fn processGroup(_: std.posix.pid_t) ProcessGroupState {
            return .{ .found = 72 };
        }

        fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
            if (pid == live_pid and signal == std.posix.SIG.KILL) kill_count += 1;
        }
    };
    FakeEffects.live_pid = own_pid;
    FakeEffects.live = real;
    FakeEffects.kill_count = 0;

    const FakeScan = struct {
        var calls: usize = 0;

        fn run(_: *Tracker) !bool {
            calls += 1;
            return true;
        }
    };
    FakeScan.calls = 0;

    const tomb_identity: Identity = switch (real.identity) {
        .linux_start_ticks => |ticks| .{ .linux_start_ticks = ticks +% 1 },
        .macos_unique_id => |unique_id| .{ .macos_unique_id = unique_id +% 1 },
    };

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = own_pid,
        .identity = tomb_identity,
        .exited = true,
    });
    tracker.macos_exited_unscanned = true;
    tracker.last_macos_lineage_scan_ms = 1_000;

    try tracker.trackChildWith(own_pid, real.parent_pid, FakeEffects);
    try tracker.trackChildWith(own_pid, real.parent_pid, FakeEffects);
    try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expect(tracker.processes.items[0].identity.eql(tomb_identity));
    try std.testing.expect(!tracker.processes.items[1].exited);
    try std.testing.expect(tracker.processes.items[1].identity.eql(real.identity));

    const summary = tracker.signalProcessesWith(std.posix.SIG.KILL, null, FakeEffects);
    try std.testing.expectEqual(@as(usize, 1), FakeEffects.kill_count);
    try std.testing.expectEqual(@as(usize, 1), summary.delivered);
    try std.testing.expect(!summary.incomplete);

    tracker.pruneMacOSExitedAt(1_001, FakeScan);
    try std.testing.expectEqual(@as(usize, 0), FakeScan.calls);
    try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].identity.eql(tomb_identity));

    tracker.pruneMacOSExitedAt(1_000 + Tracker.macos_lineage_prune_interval_ms, FakeScan);
    try std.testing.expectEqual(@as(usize, 1), FakeScan.calls);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expect(!tracker.processes.items[0].exited);
    try std.testing.expect(tracker.processes.items[0].identity.eql(real.identity));
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2510: a refresh that marks an exit keeps the flag, so the next prune scans before dropping the exited parent" {
    const alloc = std.testing.allocator;
    const live_pid = std.c.getpid();
    const live_real = try captureSnapshot(alloc, live_pid);

    const FakeEffects = struct {
        var list_calls: usize = 0;
        var reused_pid: std.posix.pid_t = 0;
        var reused_id: Identity = undefined;

        fn lineageScanSupported() bool {
            return true;
        }

        fn ownPid() std.posix.pid_t {
            return reused_pid + 1;
        }

        fn list(list_alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) (Allocator.Error || error{ProcessTreeInspectionFailed})!void {
            list_calls += 1;
            try out.append(list_alloc, reused_pid);
            if (list_calls >= 2) try out.append(list_alloc, 92);
        }

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            if (pid == reused_pid) {
                return .{
                    .identity = reused_id,
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 300,
                };
            }
            if (pid == 92) {
                return .{
                    .identity = .{ .macos_unique_id = 92 },
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 301,
                };
            }
            return error.ProcessNotFound;
        }
    };
    const FakeScan = struct {
        fn run(tracker: *Tracker) !bool {
            return tracker.refreshLineageProcessesWith(FakeEffects);
        }
    };

    FakeEffects.list_calls = 0;
    FakeEffects.reused_pid = live_pid;
    FakeEffects.reused_id = live_real.identity;

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = live_pid,
        .identity = .{ .macos_unique_id = 42 },
    });

    // The refresh lists the pid before the grandchild 92 is visible, and the pid is reused in that same scan.
    try std.testing.expect(try tracker.refreshLineageProcessesWith(FakeEffects));
    try std.testing.expectEqual(@as(usize, 1), FakeEffects.list_calls);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expect(tracker.macos_exited_unscanned);

    const due_now = (tracker.last_macos_lineage_scan_ms orelse 0) + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(due_now, FakeScan);
    try std.testing.expectEqual(@as(usize, 2), FakeEffects.list_calls);
    try std.testing.expect(tracker.containsMacOSUniqueId(92));
    try std.testing.expect(!tracker.containsMacOSUniqueId(42));
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2510: a reuse during a prune's lineage scan keeps the exited entry until a later scan adopts its child" {
    const alloc = std.testing.allocator;
    const live_pid = std.c.getpid();
    const live_real = try captureSnapshot(alloc, live_pid);

    const FakeEffects = struct {
        var list_calls: usize = 0;
        var live_capture_calls: usize = 0;
        var reused_pid: std.posix.pid_t = 0;
        var reused_id: Identity = undefined;

        fn lineageScanSupported() bool {
            return true;
        }

        fn ownPid() std.posix.pid_t {
            return reused_pid + 1;
        }

        fn list(list_alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) (Allocator.Error || error{ProcessTreeInspectionFailed})!void {
            list_calls += 1;
            try out.append(list_alloc, reused_pid);
            if (list_calls >= 2) try out.append(list_alloc, 92);
        }

        fn capture(_: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
            if (pid == reused_pid) {
                live_capture_calls += 1;
                return .{
                    .identity = if (live_capture_calls == 1) .{ .macos_unique_id = 42 } else reused_id,
                    .parent_pid = 1,
                    .parent_unique_id = 41,
                    .started_at_us = 300,
                };
            }
            if (pid == 92) {
                return .{
                    .identity = .{ .macos_unique_id = 92 },
                    .parent_pid = 1,
                    .parent_unique_id = 42,
                    .started_at_us = 301,
                };
            }
            return error.ProcessNotFound;
        }
    };
    const TwoPassScan = struct {
        fn run(t: *Tracker) !bool {
            return t.refreshLineageProcessesWith(FakeEffects);
        }
    };

    FakeEffects.list_calls = 0;
    FakeEffects.live_capture_calls = 0;
    FakeEffects.reused_pid = live_pid;
    FakeEffects.reused_id = live_real.identity;

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 90,
        .identity = .{ .macos_unique_id = 41 },
        .exited = true,
    });
    tracker.macos_exited_unscanned = true;
    tracker.last_macos_lineage_scan_ms = 1_000;

    // The first prune's scan adopts pid 42 and then sees its pid reused, so 42 becomes exited during the scan.
    const first_now = 1_000 + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(first_now, TwoPassScan);
    try std.testing.expectEqual(@as(usize, 1), FakeEffects.list_calls);
    try std.testing.expect(tracker.containsMacOSUniqueId(42));
    try std.testing.expect(tracker.macos_exited_unscanned);

    // The second prune scans again, adopts grandchild 92 through 42, and only then drops 42.
    const second_now = first_now + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(second_now, TwoPassScan);
    try std.testing.expectEqual(@as(usize, 2), FakeEffects.list_calls);
    try std.testing.expect(tracker.containsMacOSUniqueId(92));
    try std.testing.expect(!tracker.containsMacOSUniqueId(42));
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2565: a live entry that a lineage scan marks exited is kept with the flag set until a later scan drops it" {
    const alloc = std.testing.allocator;
    const own_pid = std.c.getpid();
    const real = try captureSnapshot(alloc, own_pid);

    const FakeScan = struct {
        var calls: usize = 0;

        fn run(tracker: *Tracker) !bool {
            calls += 1;
            if (calls > 1) return true;
            for (tracker.processes.items) |*process| {
                if (process.pid != std.c.getpid()) continue;
                process.exited = true;
                tracker.macos_exited_unscanned = true;
            }
            return true;
        }
    };
    FakeScan.calls = 0;

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 90,
        .identity = .{ .macos_unique_id = 41 },
        .exited = true,
    });
    try tracker.processes.append(alloc, .{
        .pid = own_pid,
        .identity = real.identity,
    });
    tracker.macos_exited_unscanned = true;
    tracker.last_macos_lineage_scan_ms = 1_000;

    // The live entry at index 1 was tracked before the scan, and the scan marks it exited.
    const first_now = 1_000 + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(first_now, FakeScan);
    try std.testing.expectEqual(@as(usize, 1), FakeScan.calls);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expect(tracker.processes.items[0].identity.eql(real.identity));
    try std.testing.expect(tracker.macos_exited_unscanned);
    try std.testing.expectEqual(first_now, tracker.last_macos_lineage_scan_ms.?);

    const second_now = first_now + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(second_now, FakeScan);
    try std.testing.expectEqual(@as(usize, 2), FakeScan.calls);
    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2565: an allocation failure for the exited snapshot keeps every entry and the cooldown state until a later prune" {
    const CountingScan = struct {
        var calls: usize = 0;

        fn run(_: *Tracker) !bool {
            calls += 1;
            return true;
        }
    };
    CountingScan.calls = 0;

    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    var tracker = Tracker{ .alloc = failing.allocator() };
    defer tracker.deinit();
    try tracker.processes.append(tracker.alloc, .{
        .pid = 90,
        .identity = .{ .macos_unique_id = 41 },
        .exited = true,
    });
    try tracker.processes.append(tracker.alloc, .{
        .pid = 91,
        .identity = .{ .macos_unique_id = 42 },
        .exited = true,
    });
    tracker.macos_exited_unscanned = true;
    tracker.last_macos_lineage_scan_ms = 1_000;

    // The next allocation is the exited snapshot, so it fails before the scan.
    failing.fail_index = failing.alloc_index;
    const due_now = 1_000 + Tracker.macos_lineage_prune_interval_ms;
    tracker.pruneMacOSExitedAt(due_now, CountingScan);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), CountingScan.calls);
    try std.testing.expectEqual(@as(usize, 2), tracker.processes.items.len);
    try std.testing.expect(tracker.processes.items[0].exited);
    try std.testing.expect(tracker.processes.items[1].exited);
    try std.testing.expect(tracker.processes.items[0].identity.eql(.{ .macos_unique_id = 41 }));
    try std.testing.expect(tracker.processes.items[1].identity.eql(.{ .macos_unique_id = 42 }));
    try std.testing.expectEqual(@as(i64, 1_000), tracker.last_macos_lineage_scan_ms.?);
    try std.testing.expect(tracker.macos_exited_unscanned);

    failing.fail_index = std.math.maxInt(usize);
    tracker.pruneMacOSExitedAt(due_now, CountingScan);
    try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
    try std.testing.expectEqual(@as(usize, 0), tracker.processes.items.len);
    try std.testing.expectEqual(due_now, tracker.last_macos_lineage_scan_ms.?);
    try std.testing.expect(!tracker.macos_exited_unscanned);
}

test "FXC-2565: exited entries that were already scanned are compacted without a lineage scan or cooldown change" {
    const alloc = std.testing.allocator;
    const own_pid = std.c.getpid();
    const real = try captureSnapshot(alloc, own_pid);

    const CountingScan = struct {
        var calls: usize = 0;

        fn run(_: *Tracker) !bool {
            calls += 1;
            return true;
        }
    };
    CountingScan.calls = 0;

    var tracker = Tracker{ .alloc = alloc };
    defer tracker.deinit();
    try tracker.processes.append(alloc, .{
        .pid = 90,
        .identity = .{ .macos_unique_id = 41 },
        .exited = true,
    });
    try tracker.processes.append(alloc, .{
        .pid = own_pid,
        .identity = real.identity,
    });
    tracker.macos_exited_unscanned = false;
    tracker.last_macos_lineage_scan_ms = 1_000;

    // The scan is due, but no exit is unscanned, so the prune only compacts.
    tracker.pruneMacOSExitedAt(1_000 + Tracker.macos_lineage_prune_interval_ms, CountingScan);
    try std.testing.expectEqual(@as(usize, 0), CountingScan.calls);
    try std.testing.expectEqual(@as(usize, 1), tracker.processes.items.len);
    try std.testing.expectEqual(own_pid, tracker.processes.items[0].pid);
    try std.testing.expect(!tracker.processes.items[0].exited);
    try std.testing.expectEqual(@as(i64, 1_000), tracker.last_macos_lineage_scan_ms.?);
    try std.testing.expect(!tracker.macos_exited_unscanned);
}
