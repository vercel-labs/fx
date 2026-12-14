//! The sandbox policy for one fx home: the parsed `~/.fx/sandbox/config.json`
//! and the placement of each shell command. An app loads one `Policy` and calls
//! `place` for each shell command. This build has no sandbox yet, so a remote
//! placement is refused. This file does I/O, so it is native only: a WASM build
//! must not reference it.
const std = @import("std");
const command_environment = @import("../execution/command_environment.zig");
const config = @import("config.zig");
const copy_consent = @import("copy_consent.zig");
const copy_scope = @import("copy_scope.zig");
const copy_writer = @import("copy_writer.zig");
const decide = @import("decide.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const io_mod = @import("../shared/io.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const no_follow = @import("no_follow.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The largest config file fx reads.
const max_config_bytes: usize = config.max_bytes;

/// Why `place` refuses.
pub const PlaceError = error{
    SandboxConfigInvalid,
    /// A remote run needs the sandbox, which this build does not have yet.
    RemoteRunnerUnavailable,
    OutOfMemory,
};

/// Why `ensureCopyConsent` stops without a refusal text.
pub const ConsentError = error{
    OutOfMemory,
    Cancelled,
    TerminalHungUp,
};

/// Result of checking copy consent for one remote worktree.
pub const ConsentOutcome = union(enum) {
    allowed,
    refused: model_context_encoding.ModelAndDisplay,
};

/// Result of checking whether `copy` covers a worktree root (reused by `fx sandbox run`).
pub const WorktreeCoverage = struct {
    covered: bool,
    /// Worktree root with links resolved (lives in `arena`).
    real_root: []const u8,
};

/// Where one shell command runs.
pub const Placed = struct {
    placement: command_environment.Placement,
    reason: ?decide.Reason = null,
};

const Loaded = union(enum) {
    /// No config file: every command runs on this machine.
    missing,
    valid: config.Config,
    /// The file could not be read or parsed. The text says why. Every shell
    /// command is refused.
    invalid: []const u8,
};

pub const Policy = struct {
    gpa: Allocator,
    /// Owns `fx_home`, `home`, and every string in `loaded`.
    arena: std.heap.ArenaAllocator,
    fx_home: []const u8 = "",
    home: []const u8 = "",
    loaded: Loaded = .missing,
    state_mutex: std.Io.Mutex = .init,
    ask_mutex: std.Io.Mutex = .init,
    added_copy_folders: std.ArrayList([]u8) = .empty,
    declines: copy_consent.DeclineTracker = .{},

    pub fn destroy(self: *Policy) void {
        const gpa = self.gpa;
        for (self.added_copy_folders.items) |folder| gpa.free(folder);
        self.added_copy_folders.deinit(gpa);
        self.declines.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Where a shell command runs in `workspace_root`. Returns `.local` or
    /// `.remote` without asking or doing remote I/O. The reason lives in `arena`.
    pub fn place(
        self: *const Policy,
        arena: Allocator,
        workspace_root: []const u8,
        command: []const u8,
        runner: ?decide.Request,
    ) PlaceError!Placed {
        const cfg: config.Config = switch (self.loaded) {
            .missing => .{},
            .valid => |value| value,
            .invalid => return error.SandboxConfigInvalid,
        };
        const decision = decide.decide(&cfg, workspace_root, command, runner);
        return .{ .placement = decision.target.placement, .reason = try dupeReason(arena, decision.reason) };
    }

    /// Whether `copy` covers `workspace_root` (links resolved on both sides).
    pub fn coversWorktree(
        self: *Policy,
        arena: Allocator,
        workspace_root: []const u8,
    ) Allocator.Error!WorktreeCoverage {
        const real_root = io_mod.realpathAlloc(arena, workspace_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try arena.dupe(u8, workspace_root),
        };
        const zio = io_mod.getIo();
        self.state_mutex.lockUncancelable(zio);
        const cfg_copy: copy_scope.Copy = switch (self.loaded) {
            .valid => |cfg| cfg.copy,
            .missing, .invalid => .{},
        };
        if (cfg_copy.all) {
            self.state_mutex.unlock(zio);
            return .{ .covered = true, .real_root = real_root };
        }
        for (self.added_copy_folders.items) |added| {
            if (copy_scope.covers(.{ .folders = &.{added} }, real_root)) {
                self.state_mutex.unlock(zio);
                return .{ .covered = true, .real_root = real_root };
            }
        }
        self.state_mutex.unlock(zio);

        // Resolve each configured folder outside the lock. A folder that does
        // not exist covers nothing.
        for (cfg_copy.folders) |folder| {
            const real_folder = io_mod.realpathAlloc(arena, folder) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (copy_scope.covers(.{ .folders = &.{real_folder} }, real_root)) {
                return .{ .covered = true, .real_root = real_root };
            }
        }
        return .{ .covered = false, .real_root = real_root };
    }

    /// Enforces copy consent before a remote run copies `workspace_root`.
    /// One question at a time per process. A Yes writes `real_root` to `copy`
    /// in `~/.fx/sandbox/config.json` and updates in-memory state; a No sets a
    /// per-turn decline mark until the person's next message.
    pub fn ensureCopyConsent(
        self: *Policy,
        arena: Allocator,
        workspace_root: []const u8,
        consent_ctx: copy_consent.Context,
    ) ConsentError!ConsentOutcome {
        const initial = try self.coversWorktree(arena, workspace_root);
        if (initial.covered) return .allowed;

        const zio = io_mod.getIo();
        self.ask_mutex.lockUncancelable(zio);
        defer self.ask_mutex.unlock(zio);

        // Re-check after acquiring the question lock: a sibling call may have
        // obtained Yes while we waited.
        const current = try self.coversWorktree(arena, workspace_root);
        if (current.covered) return .allowed;

        const session_key = consent_ctx.session_key orelse "";
        self.state_mutex.lockUncancelable(zio);
        const declined = self.declines.isDeclined(session_key, consent_ctx.turn_id);
        self.state_mutex.unlock(zio);

        const action = copy_consent.decideGate(.{
            .covered_by_config = false,
            .declined_this_turn = declined,
            .is_subagent = consent_ctx.is_subagent,
            .has_asker = consent_ctx.asker != null,
        });
        const display_root = try copy_consent.formatDisplayRoot(arena, current.real_root, self.home);
        const active_provider = self.provider();
        const safe_provider = try arena.print("{f}", .{text_utils.terminalSafe(active_provider)});

        switch (action) {
            .allow => return .allowed,
            .refuse_declined => return .{ .refused = .{ .model = try copy_consent.formatRefusalDeclined(arena, safe_provider) } },
            .refuse_subagent => return .{ .refused = try refusalSubagent(arena, display_root) },
            .refuse_no_channel => return .{ .refused = try refusalNoChannel(arena, display_root, active_provider) },
            .ask => {
                const safe_root = try arena.print("{f}", .{text_utils.terminalSafe(display_root)});
                const question = try copy_consent.buildQuestion(arena, safe_root, safe_provider);
                const answer = consent_ctx.asker.?.ask(question);
                switch (copy_consent.decideAfterAsk(answer)) {
                    .write_and_allow => {
                        var never_cancel = std.atomic.Value(bool).init(false);
                        const cancel_flag = consent_ctx.cancel_flag orelse &never_cancel;
                        const write_res = copy_writer.appendCopyFolder(
                            arena,
                            .{ .fx_home = self.fx_home, .home = self.home },
                            current.real_root,
                            cancel_flag,
                        );
                        switch (write_res) {
                            .ok => {
                                const owned_root = try self.gpa.dupe(u8, current.real_root);
                                errdefer self.gpa.free(owned_root);
                                self.state_mutex.lockUncancelable(zio);
                                defer self.state_mutex.unlock(zio);
                                try self.added_copy_folders.append(self.gpa, owned_root);
                                return .allowed;
                            },
                            .cancelled => return error.Cancelled,
                            .lock_busy => return .{ .refused = try refusalWriteFailed(arena, "config.lock was busy") },
                            .refused => |msg| return .{ .refused = try refusalWriteFailed(arena, msg) },
                            .io_failed => |msg| return .{ .refused = try refusalWriteFailed(arena, msg) },
                        }
                    },
                    .mark_declined_and_refuse_e8 => {
                        self.state_mutex.lockUncancelable(zio);
                        defer self.state_mutex.unlock(zio);
                        try self.declines.markDeclined(self.gpa, session_key, consent_ctx.turn_id);
                        return .{ .refused = .{ .model = try copy_consent.formatRefusalDeclined(arena, safe_provider) } };
                    },
                    .mark_declined_and_refuse_e15 => {
                        self.state_mutex.lockUncancelable(zio);
                        defer self.state_mutex.unlock(zio);
                        try self.declines.markDeclined(self.gpa, session_key, consent_ctx.turn_id);
                        return .{ .refused = .{ .model = try arena.dupe(u8, copy_consent.refusal_timed_out) } };
                    },
                    .refuse_no_channel => return .{ .refused = try refusalNoChannel(arena, display_root, active_provider) },
                    .cancelled => return error.Cancelled,
                    .hung_up => return error.TerminalHungUp,
                }
            },
        }
    }

    /// Drops any per-turn decline mark kept for `session_key`.
    pub fn forgetSession(self: *Policy, session_key: []const u8) void {
        const zio = io_mod.getIo();
        self.state_mutex.lockUncancelable(zio);
        defer self.state_mutex.unlock(zio);
        self.declines.forgetSession(self.gpa, session_key);
    }

    /// The config problem to show when `place` refuses. Empty when there is none.
    pub fn message(self: *const Policy) []const u8 {
        return switch (self.loaded) {
            .invalid => |text| text,
            .missing, .valid => "",
        };
    }

    pub fn fxHome(self: *const Policy) []const u8 {
        return self.fx_home;
    }

    pub fn graceMs(self: *const Policy) u32 {
        return switch (self.loaded) {
            .valid => |cfg| cfg.grace_ms,
            .missing, .invalid => (config.Config{}).grace_ms,
        };
    }

    pub fn envNames(self: *const Policy) []const []const u8 {
        return switch (self.loaded) {
            .valid => |cfg| cfg.env,
            .missing, .invalid => &.{},
        };
    }

    pub fn vcpus(self: *const Policy) ?u8 {
        return switch (self.loaded) {
            .valid => |cfg| cfg.vcpus,
            .missing, .invalid => null,
        };
    }

    /// Configured sandbox provider name or path (default `"vercel"`).
    pub fn provider(self: *const Policy) []const u8 {
        return switch (self.loaded) {
            .valid => |cfg| cfg.provider,
            .missing, .invalid => config.default_provider,
        };
    }

    /// Configured `copy` consent scope (`"all"` or folder list) for `fx sandbox status`.
    pub fn copyConfig(self: *const Policy) copy_scope.Copy {
        return switch (self.loaded) {
            .valid => |cfg| cfg.copy,
            .missing, .invalid => .{},
        };
    }

    /// Saved base snapshot from `~/.fx/sandbox/config.json`, if configured.
    pub fn snapshot(self: *const Policy) ?config.BaseSnapshot {
        return switch (self.loaded) {
            .valid => |cfg| cfg.snapshot,
            .missing, .invalid => null,
        };
    }

    /// The `include` paths configured for `workspace_root` (matching either the
    /// configured path or its symlink-resolved real path).
    pub fn includeFor(self: *const Policy, arena: Allocator, workspace_root: []const u8) Allocator.Error![]const []const u8 {
        const cfg = switch (self.loaded) {
            .valid => |c| c,
            .missing, .invalid => return &.{},
        };
        return resolvedPathsFor(arena, cfg.include, workspace_root);
    }

    /// The `bring_back` paths configured for `workspace_root`.
    pub fn bringBackFor(self: *const Policy, arena: Allocator, workspace_root: []const u8) Allocator.Error![]const []const u8 {
        const cfg = switch (self.loaded) {
            .valid => |c| c,
            .missing, .invalid => return &.{},
        };
        return resolvedPathsFor(arena, cfg.bring_back, workspace_root);
    }
};

fn resolvedPathsFor(arena: Allocator, lists: anytype, workspace_root: []const u8) Allocator.Error![]const []const u8 {
    const real_root = io_mod.realpathAlloc(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => workspace_root,
    };
    var best_len: usize = 0;
    var best_paths: []const []const u8 = &.{};
    for (lists) |entry| {
        const real_folder = io_mod.realpathAlloc(arena, entry.folder) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => entry.folder,
        };
        if (copy_scope.covers(.{ .folders = &.{real_folder} }, real_root)) {
            if (real_folder.len >= best_len) {
                best_len = real_folder.len;
                best_paths = entry.paths;
            }
        }
    }
    return best_paths;
}

fn refusalNoChannel(arena: Allocator, display_root: []const u8, provider_name: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(
        arena,
        "{s}~/.fx/sandbox/config.json does not list {f} under \"copy\", so fx did not copy it to a sandbox on {f}, and fx cannot ask here. Add {f} or a folder above it to \"copy\".",
        .{
            copy_consent.refusal_prefix,
            model_context_encoding.scalar(display_root),
            model_context_encoding.scalar(provider_name),
            model_context_encoding.scalar(display_root),
        },
    );
}

fn refusalSubagent(arena: Allocator, display_root: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(
        arena,
        "{s}~/.fx/sandbox/config.json does not list {f} under \"copy\", and a sub-agent cannot ask. Run a remote command from the main conversation first, or ask the person to add {f} to \"copy\".",
        .{
            copy_consent.refusal_prefix,
            model_context_encoding.scalar(display_root),
            model_context_encoding.scalar(display_root),
        },
    );
}

fn refusalWriteFailed(arena: Allocator, detail: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(
        arena,
        "{s}could not update ~/.fx/sandbox/config.json: {f}",
        .{ copy_consent.refusal_prefix, model_context_encoding.scalar(detail) },
    );
}

fn dupeReason(arena: Allocator, reason: ?decide.Reason) Allocator.Error!?decide.Reason {
    const value = reason orelse return null;
    return switch (value) {
        .rule => |pattern| .{ .rule = try arena.dupe(u8, pattern) },
    };
}

/// Loads the policy for `fx_home`. A missing config is a valid policy that places
/// every command locally. The load starts no process.
pub fn load(alloc: Allocator, fx_home: []const u8, home: []const u8) Allocator.Error!*Policy {
    const self = try alloc.create(Policy);
    errdefer alloc.destroy(self);
    self.* = .{ .gpa = alloc, .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer self.arena.deinit();
    const owned = self.arena.allocator();
    self.fx_home = try owned.dupe(u8, fx_home);
    self.home = try owned.dupe(u8, home);
    try read(self, owned, fx_home, home);
    return self;
}

/// Loads the policy for this process's fx home, for an app that runs tools. A
/// missing config is a valid policy that places nothing. When the load runs out
/// of memory, this logs it and returns null, so the sandbox switch has no effect.
pub fn loadForProcess(alloc: Allocator) ?*Policy {
    const home = io_mod.homeDir() orelse "";
    const fx_home = (profile_paths.activeRoot(alloc, io_mod.homeDir()) catch |err| return loadFailed(err)) orelse {
        debug_trace.logf("sandbox", "event=policy_skipped reason=no_fx_home effect=sandbox_execution_ignored", .{});
        return null;
    };
    defer alloc.free(fx_home);
    const real_home = realFxHome(alloc, fx_home) catch |err| return loadFailed(err);
    defer alloc.free(real_home);
    return load(alloc, real_home, home) catch |err| return loadFailed(err);
}

/// The fx home with its links resolved. The no-follow opens below refuse a link in any
/// part of the path, and a home can reach fx through one: macOS reaches $TMPDIR through
/// /var, a link to /private/var. A home that does not exist stays as given, so its
/// "not found" answer does not change.
fn realFxHome(alloc: Allocator, fx_home: []const u8) Allocator.Error![]u8 {
    return io_mod.realpathAlloc(alloc, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, fx_home),
    };
}

fn loadFailed(err: anyerror) ?*Policy {
    debug_trace.logf("sandbox", "event=policy_load_failed err={s} effect=sandbox_execution_ignored", .{@errorName(err)});
    return null;
}

/// Reads the config. A missing folder or file is a valid policy with no rules.
fn read(self: *Policy, arena: Allocator, fx_home: []const u8, home: []const u8) Allocator.Error!void {
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return invalid(self, arena, "could not open {s}: {f}", .{ fx_home, no_follow.words(fx_home, fx_home, err) });
    };
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch |err| {
        return invalid(self, arena, "could not open {s}/sandbox: {f}", .{ fx_home, error_words.of(err) });
    }) orelse return;
    defer sandbox.close();

    const config_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "config.json" });
    var file = io_mod.openExistingReadOnlyRegularFile(sandbox.dir, "config.json", .follow) catch |err| {
        if (err == error.FileNotFound) return;
        return invalid(self, arena, "could not open {s}: {f}", .{ config_path, error_words.of(err) });
    };
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_config_bytes + 1) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return invalid(self, arena, "could not read {s} (at most 256 KiB): {f}", .{ config_path, error_words.of(err) });
    };

    var diagnostic: config.Diagnostic = .{};
    const parsed = config.parse(arena, text, home, &diagnostic) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return invalid(self, arena, "{s}: {s}", .{ config_path, diagnostic.message });
    };
    self.loaded = .{ .valid = parsed };
}

fn invalid(self: *Policy, arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!void {
    self.loaded = .{ .invalid = try arena.print(format, args) };
}

const testing = std.testing;

/// Creates `fxhome` under `dir` and returns its absolute path.
fn makeFxHome(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    try dir.createDirPath(testing.io, "fxhome");
    return io_mod.dirRealpathAlloc(alloc, dir, "fxhome");
}

fn writeConfigFile(dir: std.Io.Dir, text: []const u8) !void {
    try dir.createDirPath(testing.io, "fxhome/sandbox");
    try dir.writeFile(testing.io, .{ .sub_path = "fxhome/sandbox/config.json", .data = text });
}

test "a missing config makes every command local" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const placed = try policy.place(arena.allocator(), "/Users/example/repo", "npm test", null);
    try testing.expectEqual(command_environment.Placement.local, placed.placement);
}

test "a remote rule places remote, and a local rule still runs here" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeConfigFile(tmp.dir, "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"remote\"},{\"command\":\"ls*\",\"runner\":\"local\"}]}");
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const remote = try policy.place(arena.allocator(), "/Users/example/repo", "zig build test", null);
    try testing.expectEqual(command_environment.Placement.remote, remote.placement);
    const local = try policy.place(arena.allocator(), "/Users/example/repo", "ls -la", null);
    try testing.expectEqual(command_environment.Placement.local, local.placement);
}

test "an invalid config refuses every command with its diagnostic" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeConfigFile(tmp.dir, "{\"provider\":[\"~/bin/sandbox\"]}");
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.SandboxConfigInvalid, policy.place(arena.allocator(), "/Users/example/repo", "ls", null));
    try testing.expect(std.mem.find(u8, policy.message(), "provider: must be a string") != null);
}

const FakeAsker = struct {
    reply: copy_consent.Answer = .yes,
    calls: usize = 0,
    last_root: [256]u8 = undefined,
    last_root_len: usize = 0,

    fn asker(self: *FakeAsker) copy_consent.Asker {
        return .{ .context = @ptrCast(self), .ask_fn = ask };
    }

    fn ask(raw: *anyopaque, question: copy_consent.Question) copy_consent.Answer {
        const self: *FakeAsker = @ptrCast(@alignCast(raw));
        self.calls += 1;
        const n = @min(question.display_root.len, self.last_root.len);
        @memcpy(self.last_root[0..n], question.display_root[0..n]);
        self.last_root_len = n;
        return self.reply;
    }
};

test "policy_consent covered by copy list or all allows without asking" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "code/app");
    const code = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "code");
    defer testing.allocator.free(code);
    const app = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "code/app");
    defer testing.allocator.free(app);

    const cfg_text = try testing.allocator.print("{{\"copy\":[\"{s}\"]}}", .{code});
    defer testing.allocator.free(cfg_text);
    try writeConfigFile(tmp.dir, cfg_text);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeAsker = .{ .reply = .no };
    const outcome = try policy.ensureCopyConsent(arena.allocator(), app, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    try testing.expectEqual(std.meta.Tag(ConsentOutcome).allowed, std.meta.activeTag(outcome));
    try testing.expectEqual(@as(usize, 0), fake.calls);
    try testing.expect((try policy.coversWorktree(arena.allocator(), app)).covered);
}

test "policy_consent uncovered with no asker refuses E7 and names the folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "repo");
    defer testing.allocator.free(repo);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outcome = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .session_key = "s1", .turn_id = 1 });
    switch (outcome) {
        .refused => |texts| {
            try testing.expect(std.mem.find(u8, texts.model, repo) != null);
            try testing.expect(std.mem.find(u8, texts.model, "cannot ask here") != null);
        },
        .allowed => return error.TestExpectedRefused,
    }
}

test "policy_consent uncovered subagent refuses E10 and ignores any asker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "repo");
    defer testing.allocator.free(repo);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeAsker = .{ .reply = .yes };
    const outcome = try policy.ensureCopyConsent(arena.allocator(), repo, .{
        .asker = fake.asker(),
        .is_subagent = true,
        .session_key = "s1",
        .turn_id = 1,
    });
    try testing.expectEqual(@as(usize, 0), fake.calls);
    switch (outcome) {
        .refused => |texts| {
            try testing.expect(std.mem.find(u8, texts.model, repo) != null);
            try testing.expect(std.mem.find(u8, texts.model, "sub-agent cannot ask") != null);
        },
        .allowed => return error.TestExpectedRefused,
    }
}

test "policy_consent asker yes writes config.json and covers subsequent calls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "repo");
    defer testing.allocator.free(repo);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeAsker = .{ .reply = .yes };
    const first = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    try testing.expectEqual(std.meta.Tag(ConsentOutcome).allowed, std.meta.activeTag(first));
    try testing.expectEqual(@as(usize, 1), fake.calls);

    // Second call is covered in-memory without asking again.
    const second = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    try testing.expectEqual(std.meta.Tag(ConsentOutcome).allowed, std.meta.activeTag(second));
    try testing.expectEqual(@as(usize, 1), fake.calls);

    // Reloaded policy also sees the folder in config.json.
    const reloaded = try load(testing.allocator, fx_home, "/Users/example");
    defer reloaded.destroy();
    try testing.expect((try reloaded.coversWorktree(arena.allocator(), repo)).covered);
}

test "policy_consent asker no declines for the turn and asks again on the next turn" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "repo");
    defer testing.allocator.free(repo);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const expected_declined = try copy_consent.formatRefusalDeclined(arena.allocator(), "vercel");
    var fake: FakeAsker = .{ .reply = .no };
    const first = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    switch (first) {
        .refused => |texts| try testing.expectEqualStrings(expected_declined, texts.model),
        .allowed => return error.TestExpectedRefused,
    }
    try testing.expectEqual(@as(usize, 1), fake.calls);

    // Same turn: declined immediately, no second question.
    const same_turn = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    switch (same_turn) {
        .refused => |texts| try testing.expectEqualStrings(expected_declined, texts.model),
        .allowed => return error.TestExpectedRefused,
    }
    try testing.expectEqual(@as(usize, 1), fake.calls);

    // Next user turn: decline cleared, asks again.
    fake.reply = .yes;
    const next_turn = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 2 });
    try testing.expectEqual(std.meta.Tag(ConsentOutcome).allowed, std.meta.activeTag(next_turn));
    try testing.expectEqual(@as(usize, 2), fake.calls);
}

test "policy_consent asker cancelled or hung_up propagates without declining or writing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "repo");
    defer testing.allocator.free(repo);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeAsker = .{ .reply = .cancelled };
    try testing.expectError(error.Cancelled, policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 }));

    fake.reply = .hung_up;
    try testing.expectError(error.TerminalHungUp, policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 }));

    // Neither cancel nor hangup set a decline mark: asking again in the same turn works.
    fake.reply = .no;
    const after = try policy.ensureCopyConsent(arena.allocator(), repo, .{ .asker = fake.asker(), .session_key = "s1", .turn_id = 1 });
    try testing.expectEqual(std.meta.Tag(ConsentOutcome).refused, std.meta.activeTag(after));
    try testing.expectEqual(@as(usize, 3), fake.calls);
}

test "policy_consent symlinked worktree resolves links before matching copy" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "real_code/app");
    const real_code = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "real_code");
    defer testing.allocator.free(real_code);
    const real_app = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "real_code/app");
    defer testing.allocator.free(real_app);
    try tmp.dir.symLink(testing.io, real_app, "link_app", .{ .is_directory = true });
    const tmp_root = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(tmp_root);
    const link_app = try std.Io.Dir.path.join(testing.allocator, &.{ tmp_root, "link_app" });
    defer testing.allocator.free(link_app);

    const cfg_text = try testing.allocator.print("{{\"copy\":[\"{s}\"]}}", .{real_code});
    defer testing.allocator.free(cfg_text);
    try writeConfigFile(tmp.dir, cfg_text);
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cov = try policy.coversWorktree(arena.allocator(), link_app);
    try testing.expect(cov.covered);
    try testing.expectEqualStrings(real_app, cov.real_root);
}
test "a sandbox config fx can't read says why in words, not by its error's name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const fx_home = try makeFxHome(alloc, tmp.dir);
    defer alloc.free(fx_home);

    // Past the 256 KiB a config may hold.
    const large = try alloc.alloc(u8, max_config_bytes + 1);
    defer alloc.free(large);
    @memset(large, ' ');
    try writeConfigFile(tmp.dir, large);
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not read {s}/sandbox/config.json (at most 256 KiB): the file is too large", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }

    // A folder where the config file goes.
    try tmp.dir.deleteFile(testing.io, "fxhome/sandbox/config.json");
    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox/config.json");
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}/sandbox/config.json: it is a link, or not the kind of file or folder fx expects", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }
}

test "an fx home that is not a folder or is a link says why in words when the config loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fx_home = try std.Io.Dir.path.join(alloc, &.{ root, "fxhome" });
    defer alloc.free(fx_home);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fxhome", .data = "not a folder" });
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}: a part of the path is not a folder", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }

    try tmp.dir.deleteFile(testing.io, "fxhome");
    try tmp.dir.createDirPath(testing.io, "elsewhere");
    try tmp.dir.symLink(testing.io, "elsewhere", "fxhome", .{ .is_directory = true });
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}: it is a link, which fx does not follow", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }
}

test "a sandbox config of exactly the 256 KiB a config may hold loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const fx_home = try makeFxHome(alloc, tmp.dir);
    defer alloc.free(fx_home);
    const head = "{\"grace_ms\":2000}";
    const text = try alloc.alloc(u8, max_config_bytes);
    defer alloc.free(text);
    @memcpy(text[0..head.len], head);
    @memset(text[head.len..], ' ');
    try writeConfigFile(tmp.dir, text);

    const policy = try load(alloc, fx_home, "/Users/example");
    defer policy.destroy();
    try testing.expectEqualStrings("", policy.message());
}
