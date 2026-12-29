const std = @import("std");
const child_env = @import("../child_env/child_env.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const git_context = @import("git_context.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const process_group = @import("../shared/process_group.zig");
const secret = @import("../auth/secret.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");

const Allocator = std.mem.Allocator;

pub const Workflow = enum {
    pull_request,
    issue,
};

pub const Draft = struct {
    title: []u8,
    body: []u8,

    pub fn deinit(self: Draft, alloc: Allocator) void {
        alloc.free(self.title);
        alloc.free(self.body);
    }
};

const PublishResult = struct {
    ok: bool,
    text: []u8,

    pub fn deinit(self: PublishResult, alloc: Allocator) void {
        alloc.free(self.text);
    }
};

const CompletedProcess = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

/// Splits a drafted PR or issue into its title line and Markdown body. The
/// draft prompts always ask for both, so text without a body is not a draft.
pub fn parseDraft(alloc: Allocator, text: []const u8) !Draft {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse return error.InvalidGithubDraft;

    const title_slice = plainTitle(trimmed[0..first_break]);
    if (title_slice.len == 0) return error.InvalidGithubDraft;

    const body_slice = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \t\r\n");
    const title = try alloc.dupe(u8, title_slice);
    errdefer alloc.free(title);
    const body = try alloc.dupe(u8, body_slice);
    return .{
        .title = title,
        .body = body,
    };
}

/// Returns the title line without the Markdown that GitHub shows literally in
/// a title: a leading heading marker and bold wrapping the whole line.
fn plainTitle(line: []const u8) []const u8 {
    var title = std.mem.trim(u8, line, " \t\r\n");

    const hashes = std.mem.findNone(u8, title, "#") orelse title.len;
    if (hashes >= 1 and hashes <= 6 and (hashes == title.len or title[hashes] == ' ' or title[hashes] == '\t')) {
        title = std.mem.trim(u8, title[hashes..], " \t");
    }

    const bold = "**";
    if (title.len > 2 * bold.len and std.mem.startsWith(u8, title, bold) and std.mem.endsWith(u8, title, bold)) {
        const inner = title[bold.len .. title.len - bold.len];
        if (std.mem.find(u8, inner, bold) == null) title = std.mem.trim(u8, inner, " \t");
    }
    return title;
}

pub fn publish(alloc: Allocator, workflow: Workflow, draft: Draft) !PublishResult {
    return publishWith(alloc, workflow, draft, git_context.prepareHere, runPublishCommand);
}

fn publishWith(alloc: Allocator, workflow: Workflow, draft: Draft, comptime prepare: anytype, comptime run_cmd: anytype) !PublishResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena);
    const prepared = try prepare(arena.allocator());
    if (prepared == .refused and command_effect.isRepoUnsafeRefusal(prepared.refused))
        return .{ .ok = false, .text = try alloc.dupe(u8, "fx could not read this repository's git config") };

    var argv = try buildPublishArgv(alloc, workflow, draft.title, draft.body);
    defer argv.deinit(alloc);

    const result = run_cmd(alloc, argv.items) catch |err| {
        return publishResultFromRunError(alloc, err);
    };
    return publishResultFromProcess(alloc, result);
}

fn buildPublishArgv(alloc: Allocator, workflow: Workflow, title: []const u8, body: []const u8) !std.ArrayList([]const u8) {
    var argv = std.ArrayList([]const u8).empty;
    errdefer argv.deinit(alloc);

    try argv.append(alloc, "gh");
    try argv.append(alloc, switch (workflow) {
        .pull_request => "pr",
        .issue => "issue",
    });
    try argv.append(alloc, "create");
    try argv.append(alloc, "--title");
    try argv.append(alloc, title);
    try argv.append(alloc, "--body");
    try argv.append(alloc, body);
    return argv;
}

fn runPublishCommand(alloc: Allocator, argv: []const []const u8) !CompletedProcess {
    return runPublishCommandWith(alloc, argv, io_mod.cloneEnvironMap, process_group.runChild);
}

fn runPublishCommandWith(alloc: Allocator, argv: []const []const u8, comptime read_env: anytype, comptime run_child: anytype) !CompletedProcess {
    // `env` stores `wiping`'s pointer, so `wiping` must outlive `defer env.deinit()`.
    var wiping: secret.Wiping = .init(alloc);
    var env = try read_env(wiping.allocator());
    defer env.deinit();
    _ = child_env.removeOwnCredentials(&env);
    const result = try run_child(alloc, io_mod.getIo(), .{
        .argv = argv,
        .environ_map = &env,
    });
    return .{
        .term = result.term,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn publishResultFromRunError(alloc: Allocator, err: anyerror) !PublishResult {
    return switch (err) {
        error.FileNotFound => .{ .ok = false, .text = try alloc.dupe(u8, "gh CLI not found in PATH") },
        else => err,
    };
}

fn publishResultFromProcess(alloc: Allocator, result: CompletedProcess) !PublishResult {
    defer alloc.free(result.stderr);

    if (!result.term.success()) {
        defer alloc.free(result.stdout);
        const stderr_trimmed = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (stderr_trimmed.len > 0) {
            return .{ .ok = false, .text = try alloc.dupe(u8, stderr_trimmed) };
        }
        return .{ .ok = false, .text = try alloc.dupe(u8, "gh command failed") };
    }

    const stdout_trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (stdout_trimmed.len == 0) {
        alloc.free(result.stdout);
        return .{ .ok = true, .text = try alloc.dupe(u8, "created successfully") };
    }
    if (stdout_trimmed.len == result.stdout.len) {
        return .{ .ok = true, .text = result.stdout };
    }

    const text = alloc.dupe(u8, stdout_trimmed) catch |err| {
        alloc.free(result.stdout);
        return err;
    };
    alloc.free(result.stdout);
    return .{ .ok = true, .text = text };
}

test "parse draft extracts title and body" {
    const draft = try parseDraft(std.testing.allocator, "Title\n\n## Summary\nhello");
    defer draft.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Title", draft.title);
    try std.testing.expectEqualStrings("## Summary\nhello", draft.body);
}

test "parse draft rejects whitespace-only input" {
    try std.testing.expectError(error.InvalidGithubDraft, parseDraft(std.testing.allocator, " \n\t "));
}

test "parse draft rejects text without a body" {
    // "Done." is what fx records when the model's final reply is empty.
    for ([_][]const u8{ "Title only", "Done.", "Title only \r\n\t " }) |text| {
        try std.testing.expectError(error.InvalidGithubDraft, parseDraft(std.testing.allocator, text));
    }
}

test "parse draft trims outer whitespace and preserves body markdown" {
    const draft = try parseDraft(
        std.testing.allocator,
        " \r\n  Title with space  \r\n\r\n  - one\r\n  - two\r\n\n",
    );
    defer draft.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Title with space", draft.title);
    try std.testing.expectEqualStrings("- one\r\n  - two", draft.body);
}

test "parse draft removes Markdown that GitHub shows literally in a title" {
    const cases = [_]struct { input: []const u8, title: []const u8, body: []const u8 }{
        .{ .input = "## Add note probe\n\n## Summary\nbody", .title = "Add note probe", .body = "## Summary\nbody" },
        .{ .input = "**Add note probe**\n\nbody", .title = "Add note probe", .body = "body" },
        .{ .input = "# **Add note probe**\n\nbody", .title = "Add note probe", .body = "body" },
        .{ .input = "#123 Keep `code` and **part** bold\n\nbody", .title = "#123 Keep `code` and **part** bold", .body = "body" },
        .{ .input = "**Bold** and **more**\n\nbody", .title = "**Bold** and **more**", .body = "body" },
        .{ .input = "__init__ runs twice\n\nbody", .title = "__init__ runs twice", .body = "body" },
    };
    for (cases) |case| {
        const draft = try parseDraft(std.testing.allocator, case.input);
        defer draft.deinit(std.testing.allocator);

        try std.testing.expectEqualStrings(case.title, draft.title);
        try std.testing.expectEqualStrings(case.body, draft.body);
    }
}

test "parse draft rejects a title that is only Markdown" {
    try std.testing.expectError(error.InvalidGithubDraft, parseDraft(std.testing.allocator, "##\n\n## Summary\nbody"));
    try std.testing.expectError(error.InvalidGithubDraft, parseDraft(std.testing.allocator, "**  **\n\nbody"));
}

test "publish argv maps pull request workflow" {
    var argv = try buildPublishArgv(std.testing.allocator, .pull_request, "A title", "Body text");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 7), argv.items.len);
    try std.testing.expectEqualStrings("gh", argv.items[0]);
    try std.testing.expectEqualStrings("pr", argv.items[1]);
    try std.testing.expectEqualStrings("create", argv.items[2]);
    try std.testing.expectEqualStrings("--title", argv.items[3]);
    try std.testing.expectEqualStrings("A title", argv.items[4]);
    try std.testing.expectEqualStrings("--body", argv.items[5]);
    try std.testing.expectEqualStrings("Body text", argv.items[6]);
}

test "publish argv maps issue workflow" {
    var argv = try buildPublishArgv(std.testing.allocator, .issue, "A title", "Body text");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 7), argv.items.len);
    try std.testing.expectEqualStrings("gh", argv.items[0]);
    try std.testing.expectEqualStrings("issue", argv.items[1]);
    try std.testing.expectEqualStrings("create", argv.items[2]);
    try std.testing.expectEqualStrings("--title", argv.items[3]);
    try std.testing.expectEqualStrings("A title", argv.items[4]);
    try std.testing.expectEqualStrings("--body", argv.items[5]);
    try std.testing.expectEqualStrings("Body text", argv.items[6]);
}

test "publish maps missing gh executable to handled failure" {
    const result = try publishResultFromRunError(std.testing.allocator, error.FileNotFound);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.ok);
    try std.testing.expectEqualStrings("gh CLI not found in PATH", result.text);
}

test "publish returns trimmed stderr for non-zero exit" {
    const stdout = try std.testing.allocator.dupe(u8, "ignored");
    const stderr = try std.testing.allocator.dupe(u8, " \nfailed to create\n ");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .exited = 1 },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.ok);
    try std.testing.expectEqualStrings("failed to create", result.text);
}

test "publish returns fallback for non-zero exit without stderr" {
    const stdout = try std.testing.allocator.dupe(u8, "ignored");
    const stderr = try std.testing.allocator.dupe(u8, " \n\t ");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .exited = 1 },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.ok);
    try std.testing.expectEqualStrings("gh command failed", result.text);
}

test "publish reports a gh that a signal ended as a failure" {
    const stdout = try std.testing.allocator.dupe(u8, "https://github.com/o/r/pull/1\n");
    const stderr = try std.testing.allocator.dupe(u8, "");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .signal = .KILL },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.ok);
    try std.testing.expectEqualStrings("gh command failed", result.text);
}

test "publish returns success fallback for empty stdout" {
    const stdout = try std.testing.allocator.dupe(u8, " \n\t ");
    const stderr = try std.testing.allocator.dupe(u8, "");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .exited = 0 },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.ok);
    try std.testing.expectEqualStrings("created successfully", result.text);
}

test "publish trims padded stdout" {
    const stdout = try std.testing.allocator.dupe(u8, " \nhttps://github.com/vercel-labs/fx/pull/1\n ");
    const stderr = try std.testing.allocator.dupe(u8, "");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .exited = 0 },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.ok);
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/fx/pull/1", result.text);
}

test "publish transfers already-trimmed stdout ownership" {
    const stdout = try std.testing.allocator.dupe(u8, "https://github.com/vercel-labs/fx/issues/2");
    const stderr = try std.testing.allocator.dupe(u8, "");

    const result = try publishResultFromProcess(std.testing.allocator, .{
        .term = .{ .exited = 0 },
        .stdout = stdout,
        .stderr = stderr,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.ok);
    try std.testing.expect(result.text.ptr == stdout.ptr);
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/fx/issues/2", result.text);
}

test "the publish command holds at the process door once a close saved" {
    const Publish = struct {
        fn run() void {
            // Only whether the start held counts.
            const result = runPublishCommand(std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }) catch return;
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Publish.run, .{}));
}

test "publish blocks all five unsafe-repo refusals without starting gh and allows ready and host refusals" {
    const safe_git = @import("../shell_command/safe_git.zig");
    const State = struct {
        var prepared: safe_git.Prepared = undefined;
        var calls: usize = 0;

        fn prepare(arena: Allocator) Allocator.Error!safe_git.Prepared {
            _ = try arena.dupe(u8, "scratch");
            return prepared;
        }

        fn run(alloc: Allocator, argv: []const []const u8) !CompletedProcess {
            calls += 1;
            try std.testing.expectEqualStrings("gh", argv[0]);
            return .{
                .term = .{ .exited = 0 },
                .stdout = try alloc.dupe(u8, "https://github.com/example/repo/pull/1\n"),
                .stderr = try alloc.dupe(u8, ""),
            };
        }
    };

    const alloc = std.testing.allocator;
    const draft = try parseDraft(alloc, "Title\n\nBody");
    defer draft.deinit(alloc);

    for ([_]Workflow{ .pull_request, .issue }) |workflow| {
        State.prepared = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } };
        State.calls = 0;
        const ok_res = try publishWith(alloc, workflow, draft, State.prepare, State.run);
        defer ok_res.deinit(alloc);
        try std.testing.expect(ok_res.ok);
        try std.testing.expectEqual(@as(usize, 1), State.calls);

        inline for (@typeInfo(safe_git.Refusal).@"enum".field_values) |field_value| {
            const reason: safe_git.Refusal = @fromBackingInt(@intCast(field_value));
            const blocked = switch (reason) {
                .repo_config_unavailable,
                .repository_mismatch,
                .unsupported_filter_name,
                .hook_config_unavailable,
                .unsupported_hook_name,
                => true,
                .git_missing,
                .git_version_unknown,
                .git_too_old,
                .timed_out,
                .cancelled,
                => false,
            };
            State.prepared = .{ .refused = reason };
            State.calls = 0;
            const res = try publishWith(alloc, workflow, draft, State.prepare, State.run);
            defer res.deinit(alloc);
            if (blocked) {
                try std.testing.expect(!res.ok);
                try std.testing.expectEqualStrings("fx could not read this repository's git config", res.text);
                try std.testing.expectEqual(@as(usize, 0), State.calls);
            } else {
                try std.testing.expect(res.ok);
                try std.testing.expectEqual(@as(usize, 1), State.calls);
            }
        }
    }
}

test "publish frees arena cleanly when prepare fails with out of memory" {
    const safe_git = @import("../shell_command/safe_git.zig");
    const State = struct {
        var calls: usize = 0;
        fn prepare(arena: Allocator) Allocator.Error!safe_git.Prepared {
            _ = try arena.alloc(u8, 64);
            return error.OutOfMemory;
        }
        fn run(_: Allocator, _: []const []const u8) !CompletedProcess {
            calls += 1;
            return error.TestUnexpectedResult;
        }
    };
    const alloc = std.testing.allocator;
    const draft = try parseDraft(alloc, "Title\n\nBody");
    defer draft.deinit(alloc);
    State.calls = 0;
    try std.testing.expectError(error.OutOfMemory, publishWith(alloc, .pull_request, draft, State.prepare, State.run));
    try std.testing.expectEqual(@as(usize, 0), State.calls);
}

test "publish command strips built-in keys including empty values, preserves caller vars, fails closed, and wipes env" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const Entry = struct { k: []const u8, v: []const u8 };
    const State = struct {
        var source: []const Entry = &.{};
        var fail_read: bool = false;
        var calls: usize = 0;
        var check_empty: bool = false;

        fn readEnv(alloc: Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map {
            if (fail_read) return error.EnvironmentUnavailable;
            var map = std.process.Environ.Map.init(alloc);
            errdefer map.deinit();
            for (source) |entry| try map.put(entry.k, entry.v);
            return map;
        }

        fn runChild(alloc: Allocator, _: std.Io, options: std.process.RunOptions) !std.process.RunResult {
            calls += 1;
            const env = options.environ_map orelse return error.TestUnexpectedResult;
            try std.testing.expect(env.get("AI_GATEWAY_API_KEY") == null);
            try std.testing.expect(env.get("GEMINI_API_KEY") == null);
            if (!check_empty) {
                try std.testing.expectEqualStrings("PUB_OIDC_VAL", env.get("VERCEL_OIDC_TOKEN").?);
                try std.testing.expectEqualStrings("PUB_GH_VAL", env.get("GH_TOKEN").?);
                try std.testing.expectEqualStrings("PUB_GITHUB_VAL", env.get("GITHUB_TOKEN").?);
                try std.testing.expectEqualStrings("/usr/bin:/bin", env.get("PATH").?);
                try std.testing.expectEqualStrings("ssh -o BatchMode=yes", env.get("GIT_SSH_COMMAND").?);
                try std.testing.expectEqualStrings("/usr/bin/true", env.get("GIT_ASKPASS").?);
                try std.testing.expectEqualStrings("/tmp/example.git", env.get("GIT_DIR").?);
                try std.testing.expectEqual(@as(usize, 7), env.count());
            } else {
                try std.testing.expectEqual(@as(usize, 1), env.count());
                try std.testing.expectEqualStrings("/usr/bin:/bin", env.get("PATH").?);
            }
            return .{
                .term = .{ .exited = 0 },
                .stdout = try alloc.dupe(u8, ""),
                .stderr = try alloc.dupe(u8, ""),
            };
        }
    };

    const alloc = std.testing.allocator;
    State.source = &.{
        .{ .k = "AI_GATEWAY_API_KEY", .v = "PUB_GW_SECRET_MARK" },
        .{ .k = "GEMINI_API_KEY", .v = "PUB_GEM_SECRET_MARK" },
        .{ .k = "VERCEL_OIDC_TOKEN", .v = "PUB_OIDC_VAL" },
        .{ .k = "GH_TOKEN", .v = "PUB_GH_VAL" },
        .{ .k = "GITHUB_TOKEN", .v = "PUB_GITHUB_VAL" },
        .{ .k = "PATH", .v = "/usr/bin:/bin" },
        .{ .k = "GIT_SSH_COMMAND", .v = "ssh -o BatchMode=yes" },
        .{ .k = "GIT_ASKPASS", .v = "/usr/bin/true" },
        .{ .k = "GIT_DIR", .v = "/tmp/example.git" },
    };
    State.fail_read = false;
    State.check_empty = false;

    for ([_][]const u8{ "PUB_GW_SECRET_MARK", "PUB_GEM_SECRET_MARK", "PUB_OIDC_VAL", "PUB_GH_VAL" }) |needle| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
        State.calls = 0;
        const res = try runPublishCommandWith(scan.allocator(), &.{"gh"}, State.readEnv, State.runChild);
        scan.allocator().free(res.stdout);
        scan.allocator().free(res.stderr);
        try std.testing.expectEqual(@as(usize, 1), State.calls);
        try scan.expectWiped();
    }

    State.source = &.{
        .{ .k = "AI_GATEWAY_API_KEY", .v = "" },
        .{ .k = "GEMINI_API_KEY", .v = "" },
        .{ .k = "PATH", .v = "/usr/bin:/bin" },
    };
    State.check_empty = true;
    State.calls = 0;
    const empty_res = try runPublishCommandWith(alloc, &.{"gh"}, State.readEnv, State.runChild);
    alloc.free(empty_res.stdout);
    alloc.free(empty_res.stderr);
    try std.testing.expectEqual(@as(usize, 1), State.calls);

    State.fail_read = true;
    State.calls = 0;
    try std.testing.expectError(error.EnvironmentUnavailable, runPublishCommandWith(alloc, &.{"gh"}, State.readEnv, State.runChild));
    try std.testing.expectEqual(@as(usize, 0), State.calls);
}

test "publish repo gate and env preparation invariants (inside fuzz)" {
    const safe_git = @import("../shell_command/safe_git.zig");
    const keys = [_][]const u8{
        "AI_GATEWAY_API_KEY",
        "GEMINI_API_KEY",
        "VERCEL_OIDC_TOKEN",
        "GH_TOKEN",
        "GITHUB_TOKEN",
        "PATH",
        "GIT_SSH_COMMAND",
        "GIT_ASKPASS",
        "GIT_DIR",
        "GIT_CONFIG_COUNT",
        "ai_gateway_api_key",
        "AI_GATEWAY_API_KEY_EXTRA",
        "GEMINI_API_KEY_2",
        "CUSTOM_ALPHA",
        "CUSTOM_BETA",
    };
    const refusals = std.enums.values(safe_git.Refusal);
    const State = struct {
        var prepared: safe_git.Prepared = undefined;
        var present: [keys.len]bool = @splat(false);
        var values: [keys.len][24]u8 = undefined;
        var lens: [keys.len]usize = @splat(0);
        var calls: usize = 0;
        var expected_kept: usize = 0;

        fn val(i: usize) []const u8 {
            return values[i][0..lens[i]];
        }

        fn prepare(_: Allocator) Allocator.Error!safe_git.Prepared {
            return prepared;
        }

        fn readEnv(alloc: Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map {
            var map = std.process.Environ.Map.init(alloc);
            errdefer map.deinit();
            for (keys, 0..) |k, i| if (present[i]) try map.put(k, val(i));
            return map;
        }

        fn runChild(alloc: Allocator, _: std.Io, options: std.process.RunOptions) !std.process.RunResult {
            calls += 1;
            const env = options.environ_map orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(expected_kept, env.count());
            for (keys, 0..) |k, i| {
                const is_own = std.mem.eql(u8, k, "AI_GATEWAY_API_KEY") or std.mem.eql(u8, k, "GEMINI_API_KEY");
                if (is_own or !present[i]) {
                    try std.testing.expect(env.get(k) == null);
                } else {
                    try std.testing.expectEqualStrings(val(i), env.get(k) orelse return error.TestUnexpectedResult);
                }
            }
            return .{
                .term = .{ .exited = 0 },
                .stdout = try alloc.dupe(u8, "https://github.com/example/repo/pull/7\n"),
                .stderr = try alloc.dupe(u8, ""),
            };
        }

        fn runCmd(alloc: Allocator, argv: []const []const u8) !CompletedProcess {
            return runPublishCommandWith(alloc, argv, readEnv, runChild);
        }
    };

    const seed: u64 = 0x4c91_a7b3_2e85_d019;
    var prng = std.Random.Xoshiro256.init(seed);
    const rng = prng.random();
    const alloc = std.testing.allocator;
    const draft = try parseDraft(alloc, "Seeded\n\nBody");
    defer draft.deinit(alloc);

    for (0..500) |trial| {
        errdefer std.debug.print("publish fuzz seed=0x{x} trial={d}\n", .{ seed, trial });
        const workflow: Workflow = if (rng.boolean()) .pull_request else .issue;
        const pick = rng.uintLessThan(usize, refusals.len + 2);
        var blocked = false;
        if (pick < 2) {
            State.prepared = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } };
        } else {
            const reason = refusals[pick - 2];
            State.prepared = .{ .refused = reason };
            blocked = command_effect.isRepoUnsafeRefusal(reason);
        }
        State.expected_kept = 0;
        for (keys, 0..) |k, i| {
            const mode = rng.uintLessThan(u8, 3);
            State.present[i] = mode != 0;
            if (mode == 1) {
                State.lens[i] = 0;
            } else if (mode == 2) {
                const len = 1 + rng.uintLessThan(usize, 16);
                for (0..len) |j| State.values[i][j] = 'a' + rng.uintLessThan(u8, 26);
                State.lens[i] = len;
            }
            const is_own = std.mem.eql(u8, k, "AI_GATEWAY_API_KEY") or std.mem.eql(u8, k, "GEMINI_API_KEY");
            if (State.present[i] and !is_own) State.expected_kept += 1;
        }
        State.calls = 0;
        const res = try publishWith(alloc, workflow, draft, State.prepare, State.runCmd);
        defer res.deinit(alloc);
        if (blocked) {
            try std.testing.expect(!res.ok);
            try std.testing.expectEqualStrings("fx could not read this repository's git config", res.text);
            try std.testing.expectEqual(@as(usize, 0), State.calls);
        } else {
            try std.testing.expect(res.ok);
            try std.testing.expectEqual(@as(usize, 1), State.calls);
        }
    }
}
