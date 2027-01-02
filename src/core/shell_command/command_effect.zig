const std = @import("std");
const command_lex = @import("command_lex.zig");
const env_settings = @import("../config/env_settings.zig");
const safe_git = @import("safe_git.zig");

const max_command_bytes = 8 * 1024;
const max_ls_operands = 64;
const max_git_pathspecs = 64;
const max_line_count = 10_000;
const max_git_log_count = 1_000;
pub const max_direct_pipeline_stages = 8;
pub const git_config_null_byte_warning = safe_git.repo_config_null_byte_warning;
pub const repoConfigHasNullByte = safe_git.repoConfigHasNullByte;

var git_prepared_for_test: if (@import("builtin").is_test) ?safe_git.Prepared else void = if (@import("builtin").is_test) null else {};

pub fn setGitPreparedForTest(prepared: ?safe_git.Prepared) void {
    comptime std.debug.assert(@import("builtin").is_test);
    git_prepared_for_test = prepared;
}

/// Whether a `safe_git.prepare` refusal comes from the repository itself rather
/// than the host git binary or a deadline/cancel check. Exhaustive so any new
/// `safe_git.Refusal` variant must be classified explicitly.
pub fn isRepoUnsafeRefusal(reason: safe_git.Refusal) bool {
    return switch (reason) {
        .repo_config_unavailable,
        .unsupported_filter_name,
        .repository_mismatch,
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
}

fn isPreparedRepoSafe(prepared: safe_git.Prepared) bool {
    return switch (prepared) {
        .ready => true,
        .refused => |reason| !isRepoUnsafeRefusal(reason),
    };
}

fn prepareGit(arena: std.mem.Allocator, cwd: []const u8) std.mem.Allocator.Error!safe_git.Prepared {
    if (@import("builtin").is_test) {
        if (git_prepared_for_test) |fixed| return fixed;
    }
    return safe_git.prepare(arena, cwd);
}

/// Whether `cwd` may proceed without a repository-refusal hold (true outside
/// macOS and Linux, and on non-repository refusals such as missing/old git or
/// timeout, which route to normal review).
pub fn isGitRepoSafe(arena: std.mem.Allocator, cwd: []const u8) std.mem.Allocator.Error!bool {
    const os = @import("builtin").target.os.tag;
    return (os != .macos and os != .linux) or isPreparedRepoSafe(try prepareGit(arena, cwd));
}

/// Whether `command` begins with the bare word `git`.
pub fn startsWithGit(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    if (!std.mem.startsWith(u8, trimmed, "git")) return false;
    return trimmed.len == 3 or std.mem.findScalar(u8, " \t\r\n;|&", trimmed[3]) != null;
}

const PrintfPolicy = struct {
    executable: []const u8,
};

const LsPolicy = struct {
    executable: []const u8,
    forced_argv: []const []const u8,
};

pub const ApprovalReason = enum {
    filesystem_write,
    network_access,
    process_or_system,
    background_process,
    dynamic_shell,
    unsupported_shell,
    unsupported_platform,
    unsupported_input_redirect,
    unsupported_argument,
    command_owned_input,
    unknown_command,
    planning_failure,
    /// fx could not apply its git safety settings in this directory.
    unsafe_git,
};

pub const EnvironmentProfile = enum {
    basic_read_only,
    git_read_only,
};

pub const DirectStage = struct {
    executable: []const u8,
    argv: []const []const u8,
    environment_profile: EnvironmentProfile,
};

pub const DirectReadOnlyPlan = struct {
    command: []const u8,
    cwd: []const u8,
    stages: []const DirectStage,
    has_git_filter: bool = false,
    /// True when any planned git stage reads repository content (`diff` or `log`).
    has_git_content_read: bool = false,

    pub fn deinit(self: *DirectReadOnlyPlan, alloc: std.mem.Allocator) void {
        for (self.stages) |stage| {
            for (stage.argv) |arg| alloc.free(arg);
            alloc.free(stage.argv);
        }
        alloc.free(self.stages);
        alloc.free(self.cwd);
        alloc.free(self.command);
        self.* = undefined;
    }
};

pub const Admission = union(enum) {
    direct_read_only: DirectReadOnlyPlan,
    approval_required: ApprovalReason,

    pub fn deinit(self: *Admission, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .direct_read_only => |*direct| direct.deinit(alloc),
            .approval_required => {},
        }
        self.* = undefined;
    }
};

pub fn plan(
    alloc: std.mem.Allocator,
    command: []const u8,
    resolved_cwd: []const u8,
    background: bool,
    target_os: std.Target.Os.Tag,
) std.mem.Allocator.Error!Admission {
    return planWithGit(alloc, command, resolved_cwd, background, target_os, .prepare, null);
}

pub fn planWithCheckedGit(alloc: std.mem.Allocator, command: []const u8, resolved_cwd: []const u8, checked_git_cwd: ?*bool, target_os: std.Target.Os.Tag) std.mem.Allocator.Error!Admission {
    return planWithGit(alloc, command, resolved_cwd, false, target_os, .prepare, checked_git_cwd);
}

/// How git stages learn whether safe git can run: prepared in the command's
/// directory, or fixed by a test.
const GitSource = union(enum) {
    prepare,
    fixed: safe_git.Prepared,
};

const GitResolver = struct {
    source: GitSource,
    cwd: []const u8,
    prepared: ?safe_git.Prepared = null,
    has_content_read: bool = false,

    /// Prepares at most once per plan, and only for a supported git stage.
    fn get(self: *GitResolver, arena: std.mem.Allocator) std.mem.Allocator.Error!safe_git.Prepared {
        if (self.prepared) |prepared| return prepared;
        const prepared = switch (self.source) {
            .prepare => try prepareGit(arena, self.cwd),
            .fixed => |fixed| fixed,
        };
        self.prepared = prepared;
        return prepared;
    }
};

fn planWithGit(
    alloc: std.mem.Allocator,
    command: []const u8,
    resolved_cwd: []const u8,
    background: bool,
    target_os: std.Target.Os.Tag,
    git_source: GitSource,
    checked_git_cwd: ?*bool,
) std.mem.Allocator.Error!Admission {
    if (checked_git_cwd) |flag| flag.* = false;
    if (background) return .{ .approval_required = .background_process };
    if (target_os != .macos and target_os != .linux) {
        return .{ .approval_required = .unsupported_platform };
    }

    const trimmed = std.mem.trim(u8, command, command_lex.whitespace);
    if (trimmed.len == 0) return .{ .approval_required = .unknown_command };
    if (trimmed.len > max_command_bytes) return .{ .approval_required = .unsupported_argument };
    if (validateShellShape(trimmed)) |reason| {
        return .{ .approval_required = reason };
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const segments = command_lex.pipe_segments(scratch, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .approval_required = .unsupported_shell },
    };
    if (segments.len == 0) return .{ .approval_required = .unknown_command };
    if (segments.len > max_direct_pipeline_stages) {
        return .{ .approval_required = .process_or_system };
    }

    var git: GitResolver = .{ .source = git_source, .cwd = resolved_cwd };
    defer {
        if (checked_git_cwd) |flag| flag.* = git.prepared != null and isPreparedRepoSafe(git.prepared.?);
    }
    var planned: std.ArrayList(TemporaryStage) = .empty;
    for (segments) |segment| {
        if (segment.text.len == 0) return .{ .approval_required = .unsupported_shell };

        const argv = command_lex.tokenize_argv(scratch, segment.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .approval_required = .unsupported_shell },
        };
        const parsed = try parseStage(scratch, argv.tokens, target_os, &git);
        switch (parsed) {
            .approval_required => |reason| return .{ .approval_required = reason },
            .direct => |stage| try planned.append(scratch, stage),
        }
    }

    var admission = try ownPlan(alloc, command, resolved_cwd, planned.items);
    admission.direct_read_only.has_git_filter = git.prepared != null and git.prepared.? == .ready and git.prepared.?.ready.has_filter;
    admission.direct_read_only.has_git_content_read = git.has_content_read;
    return admission;
}

const TemporaryStage = struct {
    executable: []const u8,
    argv: []const []const u8,
    environment_profile: EnvironmentProfile = .basic_read_only,
};

const StageAdmission = union(enum) {
    direct: TemporaryStage,
    approval_required: ApprovalReason,
};

fn validateShellShape(command: []const u8) ?ApprovalReason {
    if (!std.unicode.utf8ValidateSlice(command) or std.mem.findScalar(u8, command, 0) != null) {
        return .unsupported_shell;
    }
    if (std.mem.findScalar(u8, command, '\r') != null) return .unsupported_shell;

    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];

        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (ch == '"') {
                in_double = false;
                continue;
            }
            if (ch == '$' or ch == '`') return .dynamic_shell;
            if (ch == '\\' or ch == '\n') return .unsupported_shell;
            continue;
        }

        switch (ch) {
            '\'' => in_single = true,
            '"' => in_double = true,
            '$', '`', '*', '?', '[', '~' => return .dynamic_shell,
            '\\', '#', ';', '\n', '(', ')', '{', '}' => return .unsupported_shell,
            '&' => {
                if (i + 1 < command.len and command[i + 1] == '>') return .filesystem_write;
                return .unsupported_shell;
            },
            '|' => {
                if (i + 1 < command.len and command[i + 1] == '|') return .unsupported_shell;
            },
            '>' => return .filesystem_write,
            '<' => {
                if (i + 1 < command.len) {
                    switch (command[i + 1]) {
                        '(' => return .dynamic_shell,
                        '>' => return .filesystem_write,
                        '<', '&' => return .unsupported_shell,
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    return if (in_single or in_double) .unsupported_shell else null;
}

fn parseStage(
    alloc: std.mem.Allocator,
    tokens: []const command_lex.ArgvToken,
    target_os: std.Target.Os.Tag,
    git: *GitResolver,
) std.mem.Allocator.Error!StageAdmission {
    var words: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < tokens.len) {
        const token = tokens[index];
        if (!token.quoted and std.mem.eql(u8, token.value, "<")) {
            return .{ .approval_required = .unsupported_input_redirect };
        }
        if (isOperatorToken(token)) return .{ .approval_required = .unsupported_shell };
        try words.append(alloc, token.value);
        index += 1;
    }

    if (words.items.len == 0) return .{ .approval_required = .unknown_command };
    if (std.mem.findScalar(u8, words.items[0], '=') != null) {
        return .{ .approval_required = .dynamic_shell };
    }

    const family = try planFamily(alloc, words.items, target_os, git);
    return switch (family) {
        .approval_required => |reason| .{ .approval_required = reason },
        .direct => |stage| .{ .direct = .{
            .executable = stage.executable,
            .argv = stage.argv,
            .environment_profile = stage.environment_profile,
        } },
    };
}

fn isOperatorToken(token: command_lex.ArgvToken) bool {
    if (token.quoted) return false;
    return command_lex.isListOperator(token.value) or
        command_lex.redirection_kind(token.value);
}

fn planFamily(
    alloc: std.mem.Allocator,
    words: []const []const u8,
    target_os: std.Target.Os.Tag,
    git: *GitResolver,
) std.mem.Allocator.Error!StageAdmission {
    const command = words[0];
    if (isFilesystemMutation(command)) return .{ .approval_required = .filesystem_write };
    if (isNetworkCommand(command)) return .{ .approval_required = .network_access };
    if (isProcessOrSystemCommand(command)) return .{ .approval_required = .process_or_system };
    if (std.mem.eql(u8, command, "printf")) return planPrintf(alloc, words, target_os);
    if (std.mem.eql(u8, command, "pwd")) return planPwd(alloc, words);
    if (std.mem.eql(u8, command, "ls")) return planLs(alloc, words, target_os);
    if (std.mem.eql(u8, command, "wc")) return planWc(alloc, words);
    if (std.mem.eql(u8, command, "cat")) return planCat(alloc, words);
    if (std.mem.eql(u8, command, "head")) return planHeadOrTail(alloc, words, "/usr/bin/head");
    if (std.mem.eql(u8, command, "tail")) return planHeadOrTail(alloc, words, "/usr/bin/tail");
    if (std.mem.eql(u8, command, "grep")) return planGrep(alloc, words);
    if (std.mem.eql(u8, command, "git")) return planGit(alloc, words, git);
    return .{ .approval_required = .unknown_command };
}

fn planPrintf(
    alloc: std.mem.Allocator,
    words: []const []const u8,
    target_os: std.Target.Os.Tag,
) std.mem.Allocator.Error!StageAdmission {
    const policy = printfPolicy(target_os);
    if (words.len < 2) return .{ .approval_required = .unsupported_argument };
    const format = words[1];
    const conversions = printfStringConversionCount(format) orelse {
        return .{ .approval_required = .unsupported_argument };
    };
    if (words.len - 2 != conversions) return .{ .approval_required = .unsupported_argument };
    for (words[2..]) |data| {
        if (printfDataReadsAsOption(data)) return .{ .approval_required = .unsupported_argument };
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, policy.executable);
    try argv.appendSlice(alloc, words[1..]);
    return .{ .direct = .{
        .executable = policy.executable,
        .argv = try argv.toOwnedSlice(alloc),
    } };
}

fn printfPolicy(target_os: std.Target.Os.Tag) PrintfPolicy {
    return switch (target_os) {
        .macos, .linux => .{ .executable = "/usr/bin/printf" },
        else => unreachable,
    };
}

/// uutils printf, which is `/usr/bin/printf` on Ubuntu 26.04, reads a data
/// argument of `--help`, `--version`, `--help=x`, or `--` as its own option,
/// while the shell's printf prints it. GNU and BSD printf read no option
/// after the format, and no printf reads a single-dash data argument as one.
/// Every value read so far is a long option or the end of options, so any
/// data that starts with `--` runs in the shell instead. Pinned by "planner
/// refuses printf data that the binary reads as an option".
fn printfDataReadsAsOption(data: []const u8) bool {
    return std.mem.startsWith(u8, data, "--");
}

fn printfStringConversionCount(format: []const u8) ?usize {
    if (format.len == 0 or format[0] == '-') return null;

    var count: usize = 0;
    var index: usize = 0;
    while (index < format.len) {
        const ch = format[index];
        if (ch < 0x20 or ch > 0x7e) return null;
        if (ch == '\\') {
            if (index + 1 >= format.len or format[index + 1] != 'n') return null;
            index += 2;
            continue;
        }
        if (ch == '%') {
            if (index + 1 >= format.len) return null;
            switch (format[index + 1]) {
                '%' => {},
                's' => count += 1,
                else => return null,
            }
            index += 2;
            continue;
        }
        index += 1;
    }
    return count;
}

fn planPwd(
    alloc: std.mem.Allocator,
    words: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    if (words.len > 2 or (words.len == 2 and !std.mem.eql(u8, words[1], "-P"))) {
        return .{ .approval_required = .unsupported_argument };
    }
    const argv = try alloc.dupe([]const u8, &.{ "/bin/pwd", "-P" });
    return .{ .direct = .{
        .executable = "/bin/pwd",
        .argv = argv,
    } };
}

fn planLs(
    alloc: std.mem.Allocator,
    words: []const []const u8,
    target_os: std.Target.Os.Tag,
) std.mem.Allocator.Error!StageAdmission {
    const policy = lsPolicy(target_os);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, policy.executable);
    try argv.appendSlice(alloc, policy.forced_argv);

    var operands: std.ArrayList([]const u8) = .empty;
    var parsing_options = true;
    var explicit_separator = false;
    for (words[1..]) |word| {
        if (parsing_options and std.mem.eql(u8, word, "--")) {
            parsing_options = false;
            explicit_separator = true;
            continue;
        }
        if (parsing_options and word.len > 1 and word[0] == '-') {
            for (word[1..]) |flag| {
                const canonical = switch (flag) {
                    '1' => "-1",
                    'a' => "-a",
                    'A' => "-A",
                    'd' => "-d",
                    'F' => "-F",
                    'l', 'n' => "-n",
                    'p' => "-p",
                    else => return .{ .approval_required = .unsupported_argument },
                };
                try argv.append(alloc, canonical);
            }
            continue;
        }
        parsing_options = false;
        if (!explicit_separator and word.len > 1 and word[0] == '-') {
            return .{ .approval_required = .unsupported_argument };
        }
        try operands.append(alloc, word);
    }

    if (operands.items.len > max_ls_operands) {
        return .{ .approval_required = .unsupported_argument };
    }
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, operands.items);
    return .{ .direct = .{
        .executable = policy.executable,
        .argv = try argv.toOwnedSlice(alloc),
    } };
}

fn lsPolicy(target_os: std.Target.Os.Tag) LsPolicy {
    return switch (target_os) {
        .macos, .linux => .{
            .executable = "/bin/ls",
            .forced_argv = &.{"-q"},
        },
        else => unreachable,
    };
}

fn planWc(
    alloc: std.mem.Allocator,
    words: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, "/usr/bin/wc");
    for (words[1..]) |word| {
        if (word.len < 2 or word[0] != '-') {
            return .{ .approval_required = .unsupported_argument };
        }
        for (word[1..]) |flag| {
            const canonical = switch (flag) {
                'L' => "-L",
                'c' => "-c",
                'l' => "-l",
                'm' => "-m",
                'w' => "-w",
                else => return .{ .approval_required = .unsupported_argument },
            };
            try argv.append(alloc, canonical);
        }
    }
    return .{ .direct = .{
        .executable = "/usr/bin/wc",
        .argv = try argv.toOwnedSlice(alloc),
    } };
}

fn planCat(
    alloc: std.mem.Allocator,
    words: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    if (words.len != 1) return .{ .approval_required = .unsupported_argument };
    const argv = try alloc.dupe([]const u8, &.{"/bin/cat"});
    return .{ .direct = .{
        .executable = "/bin/cat",
        .argv = argv,
    } };
}

fn planHeadOrTail(
    alloc: std.mem.Allocator,
    words: []const []const u8,
    executable: []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var index: usize = 1;
    var count: []const u8 = "10";
    if (index < words.len and std.mem.eql(u8, words[index], "-n")) {
        if (index + 1 >= words.len or !boundedDecimal(words[index + 1], max_line_count)) {
            return .{ .approval_required = .unsupported_argument };
        }
        count = words[index + 1];
        index += 2;
    }

    if (index != words.len) return .{ .approval_required = .unsupported_argument };

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(alloc, &.{ executable, "-n", count });
    return .{ .direct = .{
        .executable = executable,
        .argv = try argv.toOwnedSlice(alloc),
    } };
}

fn planGrep(
    alloc: std.mem.Allocator,
    words: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, "/usr/bin/grep");

    var index: usize = 1;
    while (index < words.len) : (index += 1) {
        const word = words[index];
        if (std.mem.eql(u8, word, "--")) {
            index += 1;
            break;
        }
        if (word.len <= 1 or word[0] != '-') break;
        for (word[1..]) |flag| {
            const canonical = switch (flag) {
                'E' => "-E",
                'F' => "-F",
                'i' => "-i",
                'n' => "-n",
                'v' => "-v",
                else => return .{ .approval_required = .unsupported_argument },
            };
            try argv.append(alloc, canonical);
        }
    }
    if (index >= words.len) return .{ .approval_required = .unsupported_argument };
    if (words.len - index != 1) {
        return .{ .approval_required = .unsupported_argument };
    }
    try argv.append(alloc, "--");
    try argv.append(alloc, words[index]);
    return .{ .direct = .{
        .executable = "/usr/bin/grep",
        .argv = try argv.toOwnedSlice(alloc),
    } };
}

fn planGit(
    alloc: std.mem.Allocator,
    words: []const []const u8,
    git: *GitResolver,
) std.mem.Allocator.Error!StageAdmission {
    if (words.len < 2) return .{ .approval_required = .command_owned_input };
    const subcommand: safe_git.Subcommand = if (std.mem.eql(u8, words[1], "status"))
        .status
    else if (std.mem.eql(u8, words[1], "diff"))
        .diff
    else if (std.mem.eql(u8, words[1], "log"))
        .log
    else
        return .{ .approval_required = .command_owned_input };
    if (subcommand != .status) git.has_content_read = true;
    const ready = switch (try git.get(alloc)) {
        .ready => |ready| ready,
        .refused => return .{ .approval_required = .unsafe_git },
    };
    return switch (subcommand) {
        .status => planGitStatus(alloc, ready, words[2..]),
        .diff => planGitDiff(alloc, ready, words[2..]),
        .log => planGitLog(alloc, ready, words[2..]),
        .branch, .rev_parse => unreachable,
    };
}

fn directGit(ready: safe_git.Ready, argv: []const []const u8) StageAdmission {
    return .{ .direct = .{
        .executable = ready.executable,
        .argv = argv,
        .environment_profile = .git_read_only,
    } };
}

fn planGitStatus(
    alloc: std.mem.Allocator,
    ready: safe_git.Ready,
    arguments: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var argv: std.ArrayList([]const u8) = .empty;
    try safe_git.appendCommand(alloc, &argv, ready, .status);
    var operands: std.ArrayList([]const u8) = .empty;
    var parsing_options = true;
    var explicit_separator = false;
    for (arguments) |argument| {
        if (parsing_options and std.mem.eql(u8, argument, "--")) {
            parsing_options = false;
            explicit_separator = true;
            continue;
        }
        if (parsing_options and argument.len > 0 and argument[0] == '-') {
            if (std.mem.eql(u8, argument, "-sb")) {
                try argv.appendSlice(alloc, &.{ "--short", "--branch" });
                continue;
            }
            const canonical = if (std.mem.eql(u8, argument, "-s"))
                "--short"
            else if (std.mem.eql(u8, argument, "-b"))
                "--branch"
            else if (std.mem.eql(u8, argument, "--short") or
                std.mem.eql(u8, argument, "--branch") or
                std.mem.eql(u8, argument, "--porcelain") or
                std.mem.eql(u8, argument, "--porcelain=v1") or
                std.mem.eql(u8, argument, "--untracked-files=no") or
                std.mem.eql(u8, argument, "--untracked-files=normal") or
                std.mem.eql(u8, argument, "--untracked-files=all"))
                argument
            else
                return .{ .approval_required = .unsupported_argument };
            try argv.append(alloc, canonical);
            continue;
        }
        parsing_options = false;
        if (argument.len == 0 or argument[0] == ':' or (!explicit_separator and argument[0] == '-') or operands.items.len >= max_git_pathspecs) {
            return .{ .approval_required = .unsupported_argument };
        }
        try operands.append(alloc, argument);
    }
    if (explicit_separator and operands.items.len == 0) return .{ .approval_required = .unsupported_argument };
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, operands.items);
    return directGit(ready, try argv.toOwnedSlice(alloc));
}

fn planGitDiff(
    alloc: std.mem.Allocator,
    ready: safe_git.Ready,
    arguments: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var argv: std.ArrayList([]const u8) = .empty;
    try safe_git.appendCommand(alloc, &argv, ready, .diff);
    try argv.append(alloc, "--color=never");

    var index: usize = 0;
    while (index < arguments.len and !std.mem.eql(u8, arguments[index], "--")) : (index += 1) {
        const argument = arguments[index];
        if (!(std.mem.eql(u8, argument, "--cached") or
            std.mem.eql(u8, argument, "--staged") or
            std.mem.eql(u8, argument, "--stat") or
            std.mem.eql(u8, argument, "--shortstat") or
            std.mem.eql(u8, argument, "--numstat") or
            std.mem.eql(u8, argument, "--name-only") or
            std.mem.eql(u8, argument, "--name-status") or
            std.mem.eql(u8, argument, "--check") or
            std.mem.eql(u8, argument, "--no-renames")))
        {
            return .{ .approval_required = .unsupported_argument };
        }
        try argv.append(alloc, argument);
    }
    const operands = if (index < arguments.len) arguments[index + 1 ..] else &.{};
    if (operands.len > max_git_pathspecs) {
        return .{ .approval_required = .unsupported_argument };
    }
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, operands);
    return directGit(ready, try argv.toOwnedSlice(alloc));
}

fn planGitLog(
    alloc: std.mem.Allocator,
    ready: safe_git.Ready,
    arguments: []const []const u8,
) std.mem.Allocator.Error!StageAdmission {
    var argv: std.ArrayList([]const u8) = .empty;
    try safe_git.appendCommand(alloc, &argv, ready, .log);
    try argv.append(alloc, "--color=never");

    var index: usize = 0;
    while (index < arguments.len and !std.mem.eql(u8, arguments[index], "--")) : (index += 1) {
        const argument = arguments[index];
        if (std.mem.eql(u8, argument, "-n")) {
            if (index + 1 >= arguments.len or !boundedDecimal(arguments[index + 1], max_git_log_count)) {
                return .{ .approval_required = .unsupported_argument };
            }
            try argv.appendSlice(alloc, arguments[index .. index + 2]);
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--max-count=")) {
            if (!boundedDecimal(argument["--max-count=".len..], max_git_log_count)) {
                return .{ .approval_required = .unsupported_argument };
            }
            try argv.append(alloc, argument);
            continue;
        }
        if (!(std.mem.eql(u8, argument, "--oneline") or
            std.mem.eql(u8, argument, "--stat") or
            std.mem.eql(u8, argument, "--shortstat") or
            std.mem.eql(u8, argument, "--name-only") or
            std.mem.eql(u8, argument, "--name-status") or
            std.mem.eql(u8, argument, "--no-merges") or
            std.mem.eql(u8, argument, "--decorate") or
            std.mem.eql(u8, argument, "--decorate=short") or
            std.mem.eql(u8, argument, "--decorate=no")))
        {
            return .{ .approval_required = .unsupported_argument };
        }
        try argv.append(alloc, argument);
    }
    const operands = if (index < arguments.len) arguments[index + 1 ..] else &.{};
    if (operands.len > max_git_pathspecs) {
        return .{ .approval_required = .unsupported_argument };
    }
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, operands);
    return directGit(ready, try argv.toOwnedSlice(alloc));
}

fn boundedDecimal(value: []const u8, maximum: usize) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
    const parsed = std.fmt.parseUnsigned(usize, value, 10) catch return false;
    return parsed <= maximum;
}

fn isFilesystemMutation(command: []const u8) bool {
    return std.mem.eql(u8, command, "touch") or
        std.mem.eql(u8, command, "rm") or
        std.mem.eql(u8, command, "mkdir") or
        std.mem.eql(u8, command, "rmdir") or
        std.mem.eql(u8, command, "mv") or
        std.mem.eql(u8, command, "cp") or
        std.mem.eql(u8, command, "install") or
        std.mem.eql(u8, command, "chmod") or
        std.mem.eql(u8, command, "chown") or
        std.mem.eql(u8, command, "ln");
}

fn isNetworkCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "curl") or
        std.mem.eql(u8, command, "wget") or
        std.mem.eql(u8, command, "ssh") or
        std.mem.eql(u8, command, "scp") or
        std.mem.eql(u8, command, "nc");
}

fn isProcessOrSystemCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "sh") or
        std.mem.eql(u8, command, "bash") or
        std.mem.eql(u8, command, "zsh") or
        std.mem.eql(u8, command, "dash") or
        std.mem.eql(u8, command, "env") or
        std.mem.eql(u8, command, "xargs") or
        std.mem.eql(u8, command, "sudo") or
        std.mem.eql(u8, command, "doas") or
        std.mem.eql(u8, command, "kill") or
        std.mem.eql(u8, command, "pkill") or
        std.mem.eql(u8, command, "nohup");
}

fn ownPlan(
    alloc: std.mem.Allocator,
    command: []const u8,
    resolved_cwd: []const u8,
    temporary: []const TemporaryStage,
) std.mem.Allocator.Error!Admission {
    const owned_command = try alloc.dupe(u8, command);
    errdefer alloc.free(owned_command);
    const cwd = try alloc.dupe(u8, resolved_cwd);
    errdefer alloc.free(cwd);
    const stages = try alloc.alloc(DirectStage, temporary.len);
    var initialized: usize = 0;
    errdefer {
        for (stages[0..initialized]) |stage| {
            for (stage.argv) |arg| alloc.free(arg);
            alloc.free(stage.argv);
        }
        alloc.free(stages);
    }

    for (temporary, 0..) |stage, stage_index| {
        const argv = try alloc.alloc([]const u8, stage.argv.len);
        var argv_initialized: usize = 0;
        errdefer {
            for (argv[0..argv_initialized]) |arg| alloc.free(arg);
            alloc.free(argv);
        }
        for (stage.argv, 0..) |arg, arg_index| {
            argv[arg_index] = try alloc.dupe(u8, arg);
            argv_initialized += 1;
        }
        stages[stage_index] = .{
            .executable = stage.executable,
            .argv = argv,
            .environment_profile = stage.environment_profile,
        };
        initialized += 1;
    }

    return .{ .direct_read_only = .{
        .command = owned_command,
        .cwd = cwd,
        .stages = stages,
    } };
}

test "planner canonicalizes pwd to a fixed physical path" {
    var admission = try plan(
        std.testing.allocator,
        "pwd",
        "/workspace",
        false,
        .macos,
    );
    defer admission.deinit(std.testing.allocator);

    switch (admission) {
        .direct_read_only => |direct| {
            try std.testing.expectEqualStrings("/workspace", direct.cwd);
            try std.testing.expectEqual(@as(usize, 1), direct.stages.len);
            try std.testing.expectEqualStrings("/bin/pwd", direct.stages[0].executable);
            try std.testing.expectEqual(@as(usize, 2), direct.stages[0].argv.len);
            try std.testing.expectEqualStrings("/bin/pwd", direct.stages[0].argv[0]);
            try std.testing.expectEqualStrings("-P", direct.stages[0].argv[1]);
            try std.testing.expectEqual(EnvironmentProfile.basic_read_only, direct.stages[0].environment_profile);
        },
        .approval_required => |reason| {
            std.debug.print("unexpected approval reason: {s}\n", .{@tagName(reason)});
            return error.TestExpectedDirectPlan;
        },
    }
}

/// Planner tests use a fixed safe-git result, so they do not depend on the
/// host's git. `safe_git.zig` tests the real preparation.
const test_git: GitSource = .{ .fixed = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } } };

fn expectDirect(command: []const u8, target_os: std.Target.Os.Tag) !Admission {
    const admission = try planWithGit(
        std.testing.allocator,
        command,
        "/workspace",
        false,
        target_os,
        test_git,
        null,
    );
    if (admission == .approval_required) {
        std.debug.print(
            "expected direct plan for \"{s}\", got {s}\n",
            .{ command, @tagName(admission.approval_required) },
        );
        var unexpected = admission;
        defer unexpected.deinit(std.testing.allocator);
        return error.TestExpectedDirectPlan;
    }
    return admission;
}

fn expectApproval(
    command: []const u8,
    background: bool,
    target_os: std.Target.Os.Tag,
    expected: ApprovalReason,
) !void {
    return expectApprovalWithGit(command, background, target_os, expected, test_git);
}

fn expectApprovalWithGit(
    command: []const u8,
    background: bool,
    target_os: std.Target.Os.Tag,
    expected: ApprovalReason,
    git_source: GitSource,
) !void {
    var admission = try planWithGit(
        std.testing.allocator,
        command,
        "/workspace",
        background,
        target_os,
        git_source,
        null,
    );
    defer admission.deinit(std.testing.allocator);

    switch (admission) {
        .direct_read_only => return error.TestExpectedApproval,
        .approval_required => |reason| try std.testing.expectEqual(expected, reason),
    }
}

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_arg, actual_arg| {
        try std.testing.expectEqualStrings(expected_arg, actual_arg);
    }
}

/// Appends `value` as one single-quoted shell word. Single quotes cannot be
/// escaped inside single quotes, so each one closes the word, adds an escaped
/// quote, and reopens it.
fn appendShellSingleQuoted(
    list: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    value: []const u8,
) !void {
    try list.append(alloc, '\'');
    for (value) |byte| {
        if (byte == '\'') {
            try list.appendSlice(alloc, "'\\''");
        } else {
            try list.append(alloc, byte);
        }
    }
    try list.append(alloc, '\'');
}

fn buildPrintfCommand(
    alloc: std.mem.Allocator,
    format: []const u8,
    data: []const []const u8,
) ![]u8 {
    var command: std.ArrayList(u8) = .empty;
    errdefer command.deinit(alloc);
    try command.appendSlice(alloc, "printf ");
    try appendShellSingleQuoted(&command, alloc, format);
    for (data) |value| {
        try command.append(alloc, ' ');
        try appendShellSingleQuoted(&command, alloc, value);
    }
    return command.toOwnedSlice(alloc);
}

test "shell quoting writes a single quote as close, escaped quote, reopen" {
    const cases = [_]struct { value: []const u8, expected: []const u8 }{
        .{ .value = "it's", .expected = "printf '%s' 'it'\\''s'" },
        .{ .value = "", .expected = "printf '%s' ''" },
        .{ .value = "'''", .expected = "printf '%s' ''\\'''\\'''\\'''" },
        .{ .value = "'x", .expected = "printf '%s' ''\\''x'" },
        .{ .value = "x'", .expected = "printf '%s' 'x'\\'''" },
    };
    for (cases) |case| {
        const command = try buildPrintfCommand(std.testing.allocator, "%s", &.{case.value});
        defer std.testing.allocator.free(command);
        try std.testing.expectEqualStrings(case.expected, command);
    }
}

fn expectNativePrintfEquivalent(command: []const u8, target_os: std.Target.Os.Tag) !void {
    var admission = try expectDirect(command, target_os);
    defer admission.deinit(std.testing.allocator);
    const argv = admission.direct_read_only.stages[0].argv;

    const shell_argv = [_][]const u8{ "/bin/sh", "-lc", command };
    const shell_result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &shell_argv,
    });
    defer std.testing.allocator.free(shell_result.stdout);
    defer std.testing.allocator.free(shell_result.stderr);

    const direct_result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = argv,
    });
    defer std.testing.allocator.free(direct_result.stdout);
    defer std.testing.allocator.free(direct_result.stderr);

    if (!std.meta.eql(shell_result.term, direct_result.term) or
        !std.mem.eql(u8, shell_result.stdout, direct_result.stdout) or
        !std.mem.eql(u8, shell_result.stderr, direct_result.stderr))
    {
        std.debug.print(
            "native printf mismatch target={s} command={s} shell_term={any} direct_term={any} shell_stdout={any} direct_stdout={any} shell_stderr={any} direct_stderr={any}\n",
            .{
                @tagName(target_os),
                command,
                shell_result.term,
                direct_result.term,
                shell_result.stdout,
                direct_result.stdout,
                shell_result.stderr,
                direct_result.stderr,
            },
        );
        return error.TestExpectedEqual;
    }
}

test "planner admits the reviewed direct command matrix" {
    const cases = [_][]const u8{
        "printf 'hello\\n'",
        "printf x",
        "printf '%%'",
        "printf '%s' '-h'",
        "printf '%s' '-V'",
        "printf '%s%s' one two",
        "printf '$(touch x)'",
        "pwd",
        "pwd -P",
        "ls",
        "ls src",
        "ls -la src",
        "ls -- -option-looking-path",
        "wc",
        "wc -Lclmw",
        "cat",
        "head",
        "head -n 20",
        "tail -n 20",
        "grep -n TODO",
        "grep -Fi -- '-needle'",
        "git status",
        "git status --short --branch",
        "git diff --stat",
        "git diff --name-only -- src",
        "git log --oneline -n 5",
        "git log --max-count=20 -- src",
        "printf x | wc -c",
        "git status --short | wc -l",
    };

    for (cases) |command| {
        var admission = try expectDirect(command, .macos);
        admission.deinit(std.testing.allocator);
    }

    try expectApproval(
        "wc -c < input.txt",
        false,
        .linux,
        .unsupported_input_redirect,
    );
}

test "planner returns stable reasons for approval-bearing forms" {
    const Case = struct {
        command: []const u8,
        reason: ApprovalReason,
        target_os: std.Target.Os.Tag = .macos,
    };
    const cases = [_]Case{
        .{ .command = "touch created.txt", .reason = .filesystem_write },
        .{ .command = "printf x>created.txt", .reason = .filesystem_write },
        .{ .command = "printf x >> created.txt", .reason = .filesystem_write },
        .{ .command = "printf x 2>errors.txt", .reason = .filesystem_write },
        .{ .command = "cat <> state.txt", .reason = .filesystem_write },
        .{ .command = "rm file", .reason = .filesystem_write },
        .{ .command = "curl https://example.com", .reason = .network_access },
        .{ .command = "printf \"$(touch created.txt)\"", .reason = .dynamic_shell },
        .{ .command = "printf `touch created.txt`", .reason = .dynamic_shell },
        .{ .command = "cat <(touch created.txt)", .reason = .dynamic_shell },
        .{ .command = "git status && touch created.txt", .reason = .unsupported_shell },
        .{ .command = "printf x | tee created.txt", .reason = .unknown_command },
        .{ .command = "printf x | wc -c < input.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "sh -c 'printf x'", .reason = .process_or_system },
        .{ .command = "PATH=/tmp ls", .reason = .dynamic_shell },
        .{ .command = "pwd -L", .reason = .unsupported_argument },
        .{ .command = "pwd extra", .reason = .unsupported_argument },
        .{ .command = "ls -R", .reason = .unsupported_argument },
        .{ .command = "ls -L linked-dir", .reason = .unsupported_argument },
        .{ .command = "ls --color=always", .reason = .unsupported_argument },
        .{ .command = "ls -e", .reason = .unsupported_argument },
        .{ .command = "wc -c input.txt", .reason = .unsupported_argument },
        .{ .command = "wc -c /dev/null", .reason = .unsupported_argument },
        .{ .command = "wc -c fifo", .reason = .unsupported_argument },
        .{ .command = "wc --files0-from=paths", .reason = .unsupported_argument },
        .{ .command = "git -C other status", .reason = .command_owned_input },
        .{ .command = "git push origin HEAD", .reason = .command_owned_input },
        .{ .command = "git status --ignored", .reason = .unsupported_argument },
        .{ .command = "git status --", .reason = .unsupported_argument },
        .{ .command = "git diff --ext-diff", .reason = .unsupported_argument },
        .{ .command = "git diff HEAD", .reason = .unsupported_argument },
        .{ .command = "git log -p", .reason = .unsupported_argument },
        .{ .command = "git log -n 1001", .reason = .unsupported_argument },
        .{ .command = "git log --format='%x00'", .reason = .unsupported_argument },
        .{ .command = "cat -n README.md", .reason = .unsupported_argument },
        .{ .command = "cat README.md", .reason = .unsupported_argument },
        .{ .command = "cat /tmp/.ssh/id_ed25519", .reason = .unsupported_argument },
        .{ .command = "head README.md", .reason = .unsupported_argument },
        .{ .command = "head -n 20 README.md", .reason = .unsupported_argument },
        .{ .command = "head -n -1 README.md", .reason = .unsupported_argument },
        .{ .command = "head -n 10001 README.md", .reason = .unsupported_argument },
        .{ .command = "tail app.log", .reason = .unsupported_argument },
        .{ .command = "tail -f app.log", .reason = .unsupported_argument },
        .{ .command = "grep TODO src", .reason = .unsupported_argument },
        .{ .command = "grep token /tmp/.env", .reason = .unsupported_argument },
        .{ .command = "grep -r TODO src", .reason = .unsupported_argument },
        .{ .command = "grep -e TODO src", .reason = .unsupported_argument },
        .{ .command = "grep -n", .reason = .unsupported_argument },
        .{ .command = "unknown-reader file", .reason = .unknown_command },
        .{ .command = "wc -c < input.txt", .reason = .unsupported_input_redirect },
        .{ .command = "wc -c < input.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "printf \"$HOME\"", .reason = .dynamic_shell },
        .{ .command = "printf \"$x\"", .reason = .dynamic_shell },
        .{ .command = "printf \"a\\q\"", .reason = .unsupported_shell },
        .{ .command = "printf $'x'", .reason = .dynamic_shell },
        .{ .command = "printf x # comment", .reason = .unsupported_shell },
        .{ .command = "printf", .reason = .unsupported_argument },
        .{ .command = "printf ''", .reason = .unsupported_argument },
        .{ .command = "printf '' x", .reason = .unsupported_argument },
        .{ .command = "printf --help", .reason = .unsupported_argument },
        .{ .command = "printf --", .reason = .unsupported_argument },
        .{ .command = "printf -- x", .reason = .unsupported_argument },
        .{ .command = "printf '%s' '--help'", .reason = .unsupported_argument },
        .{ .command = "printf '%s' '--version'", .reason = .unsupported_argument },
        .{ .command = "printf '%s' '--'", .reason = .unsupported_argument },
        .{ .command = "printf %q x", .reason = .unsupported_argument },
        .{ .command = "printf %b '\\x41'", .reason = .unsupported_argument },
        .{ .command = "printf %d 1.5", .reason = .unsupported_argument },
        .{ .command = "printf '%100s' x", .reason = .unsupported_argument },
        .{ .command = "printf 'hello\\n' extra", .reason = .unsupported_argument },
        .{ .command = "printf %% extra", .reason = .unsupported_argument },
        .{ .command = "printf '%s'", .reason = .unsupported_argument },
        .{ .command = "printf '%s%s' one", .reason = .unsupported_argument },
        .{ .command = "printf x\\ y", .reason = .unsupported_shell },
        .{ .command = "printf x \\\n y", .reason = .unsupported_shell },
        .{ .command = "wc -c < first.txt < second.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "pwd < input.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "printf x < input.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "ls < input.txt", .reason = .unsupported_input_redirect, .target_os = .linux },
        .{ .command = "printf x\r|wc -c", .reason = .unsupported_shell },
        .{ .command = "ls alpha\rbeta", .reason = .unsupported_shell },
        .{ .command = "printf 'x\ry'", .reason = .unsupported_shell },
        .{ .command = "printf *.txt", .reason = .dynamic_shell },
        .{ .command = "printf ~", .reason = .dynamic_shell },
        .{ .command = "printf 'unterminated", .reason = .unsupported_shell },
        .{ .command = "", .reason = .unknown_command },
    };

    for (cases) |case| {
        try expectApproval(case.command, false, case.target_os, case.reason);
    }
}

test "planner preserves quoted shell metacharacters as literal argv" {
    const cases = [_]struct {
        command: []const u8,
        expected: []const u8,
    }{
        .{ .command = "printf '%s' '<'", .expected = "<" },
        .{ .command = "printf '%s' '>'", .expected = ">" },
        .{ .command = "printf '%s' '|'", .expected = "|" },
        .{ .command = "printf '%s' ';'", .expected = ";" },
        .{ .command = "printf '%s' '&'", .expected = "&" },
    };
    for (cases) |case| {
        var admission = try expectDirect(case.command, .linux);
        defer admission.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(
            case.expected,
            admission.direct_read_only.stages[0].argv[2],
        );
    }

    try expectApproval(
        "wc -c '<' /etc/passwd",
        false,
        .linux,
        .unsupported_argument,
    );
}

test "planner enforces background and platform boundaries" {
    try expectApproval("pwd", true, .macos, .background_process);
    try expectApproval("pwd", false, .windows, .unsupported_platform);
}

test "planner bounds direct pipelines at eight stages" {
    const accepted = "printf x | wc -c | wc -c | wc -c | wc -c | wc -c | wc -c | wc -c";
    var direct = try expectDirect(accepted, .linux);
    direct.deinit(std.testing.allocator);

    const rejected = accepted ++ " | wc -c";
    try expectApproval(rejected, false, .linux, .process_or_system);
}

test "planner canonicalizes target policies and per-stage environments" {
    var admission = try expectDirect("ls -la src | wc -c", .linux);
    defer admission.deinit(std.testing.allocator);
    const direct = admission.direct_read_only;

    try std.testing.expectEqual(@as(usize, 2), direct.stages.len);
    try std.testing.expectEqualStrings("/bin/ls", direct.stages[0].executable);
    try std.testing.expectEqualStrings("-q", direct.stages[0].argv[1]);
    try std.testing.expectEqualStrings("-n", direct.stages[0].argv[2]);
    try std.testing.expectEqualStrings("-a", direct.stages[0].argv[3]);
    try std.testing.expectEqualStrings("--", direct.stages[0].argv[4]);
    try std.testing.expectEqualStrings("src", direct.stages[0].argv[5]);
    try std.testing.expectEqual(EnvironmentProfile.basic_read_only, direct.stages[0].environment_profile);

    try std.testing.expectEqualStrings("/usr/bin/wc", direct.stages[1].executable);
    try std.testing.expectEqualStrings("-c", direct.stages[1].argv[1]);
    try std.testing.expectEqual(EnvironmentProfile.basic_read_only, direct.stages[1].environment_profile);
}

test "planner pins read-only git inspection to hardened argv and environment" {
    var admission = try expectDirect("git diff --name-only -- src", .linux);
    defer admission.deinit(std.testing.allocator);
    const stage = admission.direct_read_only.stages[0];

    try std.testing.expectEqual(EnvironmentProfile.git_read_only, stage.environment_profile);
    try std.testing.expectEqualStrings("/usr/bin/git", stage.executable);
    const expected = [_][]const u8{
        "/usr/bin/git",
        "--no-pager",
        "--no-optional-locks",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "log.showSignature=false",
        "-c",
        "format.pretty=medium",
        "-c",
        "gpg.program=false",
        "-c",
        "gpg.openpgp.program=false",
        "-c",
        "gpg.ssh.program=false",
        "-c",
        "gpg.x509.program=false",
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--ignore-submodules=all",
        "--color=never",
        "--name-only",
        "--",
        "src",
    };
    try expectArgv(&expected, stage.argv);
}

test "planner blanks repository filters and falls back to review when safe git refuses" {
    const with_filter: GitSource = .{ .fixed = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{"evil"} } } };
    var admission = try planWithGit(std.testing.allocator, "git status --short", "/workspace", false, .linux, with_filter, null);
    defer admission.deinit(std.testing.allocator);
    const argv = admission.direct_read_only.stages[0].argv;
    for ([_][]const u8{ "filter.evil.clean=", "filter.evil.smudge=", "filter.evil.process=", "filter.evil.required=false" }) |override| {
        for (argv, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, override)) {
                try std.testing.expectEqualStrings("-c", argv[index - 1]);
                break;
            }
        } else return error.TestExpectedFilterOverride;
    }

    const refused: GitSource = .{ .fixed = .{ .refused = .repository_mismatch } };
    for ([_][]const u8{ "git status", "git diff --stat", "git log --oneline -n 5", "git status --short | wc -l" }) |command| {
        try expectApprovalWithGit(command, false, .linux, .unsafe_git, refused);
    }
    // Subcommands that are never auto-run keep their own reason.
    try expectApprovalWithGit("git push origin HEAD", false, .linux, .command_owned_input, refused);
    try expectApprovalWithGit("git status --ignored", false, .linux, .unsupported_argument, test_git);
}

test "git config null byte helper detects startsWithGit and keeps unavailable refusal unsafe_git" {
    const unavail: GitSource = .{ .fixed = .{ .refused = .repo_config_unavailable } };
    for ([_][]const u8{ "git status", "git diff --stat", "git log --oneline -n 5", "git status --short | wc -l" }) |command| {
        try expectApprovalWithGit(command, false, .linux, .unsafe_git, unavail);
    }

    try std.testing.expect(startsWithGit("git"));
    try std.testing.expect(startsWithGit("git status"));
    try std.testing.expect(startsWithGit("  \tgit\tdiff"));
    try std.testing.expect(startsWithGit("git|cat"));
    try std.testing.expect(startsWithGit("git;echo"));
    try std.testing.expect(!startsWithGit(""));
    try std.testing.expect(!startsWithGit("git-lfs"));
    try std.testing.expect(!startsWithGit("github"));
    try std.testing.expect(!startsWithGit("echo git"));
    try std.testing.expect(!startsWithGit("git/foo"));
}

test "planner limits bounded readers to pipeline input" {
    const cases = [_]struct {
        command: []const u8,
        expected: []const []const u8,
    }{
        .{ .command = "cat", .expected = &.{"/bin/cat"} },
        .{ .command = "head -n 25", .expected = &.{ "/usr/bin/head", "-n", "25" } },
        .{ .command = "tail", .expected = &.{ "/usr/bin/tail", "-n", "10" } },
        .{ .command = "grep -Fin needle", .expected = &.{ "/usr/bin/grep", "-F", "-i", "-n", "--", "needle" } },
    };
    for (cases) |case| {
        var admission = try expectDirect(case.command, .macos);
        defer admission.deinit(std.testing.allocator);
        const stage = admission.direct_read_only.stages[0];
        try std.testing.expectEqual(EnvironmentProfile.basic_read_only, stage.environment_profile);
        try expectArgv(case.expected, stage.argv);
    }
}

test "planner target policies use reviewed absolute executables and argv" {
    for ([_]std.Target.Os.Tag{ .macos, .linux }) |target_os| {
        const printf_policy = printfPolicy(target_os);
        try std.testing.expectEqualStrings("/usr/bin/printf", printf_policy.executable);

        const ls_policy = lsPolicy(target_os);
        try std.testing.expectEqualStrings("/bin/ls", ls_policy.executable);
        try std.testing.expectEqualSlices([]const u8, &.{"-q"}, ls_policy.forced_argv);

        const commands = [_][]const u8{
            "printf x",
            "pwd",
            "ls -1aAdFlnp",
            "wc -Lclmw",
        };
        for (commands) |command| {
            var admission = try expectDirect(command, target_os);
            defer admission.deinit(std.testing.allocator);
            const direct = admission.direct_read_only;
            for (direct.stages) |stage| {
                try std.testing.expect(std.Io.Dir.path.isAbsolute(stage.executable));
                try std.testing.expectEqualStrings(stage.executable, stage.argv[0]);
                try std.testing.expectEqual(EnvironmentProfile.basic_read_only, stage.environment_profile);
                for (stage.argv) |arg| {
                    try std.testing.expect(!std.mem.eql(u8, arg, "sh"));
                    try std.testing.expect(!std.mem.eql(u8, arg, "bash"));
                    try std.testing.expect(!std.mem.eql(u8, arg, "cmd"));
                    try std.testing.expect(!std.mem.eql(u8, arg, "just-bash"));
                    try std.testing.expect(!std.mem.eql(u8, arg, "-P") or std.mem.eql(u8, stage.executable, "/bin/pwd"));
                }
            }
        }
    }
}

test "planner accepts every reviewed wc flag and rejects every operand" {
    const accepted = [_][]const u8{
        "wc",
        "wc -L",
        "wc -c",
        "wc -l",
        "wc -m",
        "wc -w",
        "wc -Lclmw",
        "wc -L -c -l -m -w",
    };
    for (accepted) |command| {
        var admission = try expectDirect(command, .linux);
        admission.deinit(std.testing.allocator);
    }

    const operands = [_][]const u8{
        "wc file",
        "wc -c file",
        "wc /dev/null",
        "wc fifo",
        "wc --",
        "wc --bytes",
    };
    for (operands) |command| {
        try expectApproval(command, false, .linux, .unsupported_argument);
    }
}

test "planner implements the total portable printf grammar" {
    const accepted = [_][]const u8{
        "printf x",
        "printf 'hello world'",
        "printf 'hello\\n'",
        "printf '%%%%'",
        "printf '%s' ''",
        "printf '%s' '-leading'",
        "printf '%s' '100%'",
        "printf '%s' '\\x41'",
        "printf '%s' 'caf\u{00e9}'",
        "printf '%s%s' one two",
        "printf 'a\\n%%:%s' value",
        "printf 'a'\"b\"",
    };
    for (accepted) |command| {
        var admission = try expectDirect(command, .macos);
        admission.deinit(std.testing.allocator);
    }

    const rejected = [_][]const u8{
        "printf ''",
        "printf '-x'",
        "printf '%s'",
        "printf x extra",
        "printf '%s' one two",
        "printf '%s%s' one",
        "printf '%b' x",
        "printf '%q' x",
        "printf '%d' 1",
        "printf '%-s' x",
        "printf '%1s' x",
        "printf '%.1s' x",
        "printf '%1$s' x",
        "printf '\\t'",
        "printf '\\c'",
        "printf '\\101'",
        "printf '\\x41'",
        "printf '%'",
        "printf '\\'",
    };
    for (rejected) |command| {
        try expectApproval(command, false, .macos, .unsupported_argument);
    }
}

test "planner generated printf grammar accepts only exact productions and data counts" {
    const alloc = std.testing.allocator;
    const data_classes = [_][]const u8{
        "",
        "-leading",
        "-h",
        "-V",
        "-",
        "100%",
        "\\x41",
        "printable ASCII",
        "caf\u{00e9}",
    };
    const zero_data_formats = [_][]const u8{
        "x",
        "hello world",
        "hello\\n",
        "%%",
        "literal\\npercent:%%",
    };
    for (zero_data_formats) |format| {
        const command = try buildPrintfCommand(alloc, format, &.{});
        defer alloc.free(command);
        var admission = try expectDirect(command, .macos);
        admission.deinit(alloc);

        const surplus = try buildPrintfCommand(alloc, format, &.{data_classes[0]});
        defer alloc.free(surplus);
        try expectApproval(surplus, false, .macos, .unsupported_argument);
    }

    const one_data_formats = [_][]const u8{
        "%s",
        "prefix:%s",
        "%s:suffix",
        "a\\n%%:%s",
    };
    for (one_data_formats) |format| {
        for (data_classes) |data| {
            const command = try buildPrintfCommand(alloc, format, &.{data});
            defer alloc.free(command);
            var admission = try expectDirect(command, .linux);
            admission.deinit(alloc);
        }

        const missing = try buildPrintfCommand(alloc, format, &.{});
        defer alloc.free(missing);
        try expectApproval(missing, false, .linux, .unsupported_argument);
        const surplus = try buildPrintfCommand(
            alloc,
            format,
            &.{ data_classes[0], data_classes[1] },
        );
        defer alloc.free(surplus);
        try expectApproval(surplus, false, .linux, .unsupported_argument);
    }

    for (data_classes) |first| {
        for (data_classes) |second| {
            const command = try buildPrintfCommand(alloc, "%s:%s", &.{ first, second });
            defer alloc.free(command);
            var admission = try expectDirect(command, .macos);
            admission.deinit(alloc);
        }
    }

    for ([_][]const u8{
        "",
        "-leading",
        "%b",
        "%q",
        "%d",
        "%-s",
        "%1s",
        "%.1s",
        "%1$s",
        "\\t",
        "\\c",
        "\\101",
        "\\x41",
        "%",
        "\\",
    }) |format| {
        const command = try buildPrintfCommand(alloc, format, &.{"x"});
        defer alloc.free(command);
        try expectApproval(command, false, .macos, .unsupported_argument);
    }
}

test "planner preserves accepted printf argv exactly" {
    var admission = try expectDirect("printf '%s%s' '-x' 'caf\u{00e9}'", .macos);
    defer admission.deinit(std.testing.allocator);
    const argv = admission.direct_read_only.stages[0].argv;
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("/usr/bin/printf", argv[0]);
    try std.testing.expectEqualStrings("%s%s", argv[1]);
    try std.testing.expectEqualStrings("-x", argv[2]);
    try std.testing.expectEqualStrings("caf\u{00e9}", argv[3]);
}

test "planner refuses printf data that the binary reads as an option" {
    const alloc = std.testing.allocator;
    // uutils printf 0.10.0 reads the first five as options after the format.
    // The rest share the `--` prefix of every long option.
    const option_like = [_][]const u8{
        "--help",
        "--version",
        "--help=x",
        "--version=1",
        "--",
        "--he",
        "--x",
        "---",
    };
    for ([_]std.Target.Os.Tag{ .macos, .linux }) |target_os| {
        for (option_like) |data| {
            for ([_][]const u8{ "%s", "prefix:%s" }) |format| {
                const command = try buildPrintfCommand(alloc, format, &.{data});
                defer alloc.free(command);
                try expectApproval(command, false, target_os, .unsupported_argument);
            }
            const first = try buildPrintfCommand(alloc, "%s:%s", &.{ data, "x" });
            defer alloc.free(first);
            try expectApproval(first, false, target_os, .unsupported_argument);
            const later = try buildPrintfCommand(alloc, "%s:%s", &.{ "x", data });
            defer alloc.free(later);
            try expectApproval(later, false, target_os, .unsupported_argument);
        }
    }
}

test "planner native printf forms match shell-visible execution" {
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    const commands = [_][]const u8{
        "printf x",
        "printf 'hello\\n'",
        "printf '%%'",
        "printf '%s' '-h'",
        "printf '%s' '-V'",
        "printf '%s' '-'",
        "printf '%s%s' '-x' '-h'",
        "printf '%s%s' one two",
        "printf '%s' 'caf\u{00e9}'",
    };
    for (commands) |command| {
        try expectNativePrintfEquivalent(command, builtin.target.os.tag);
    }
}

test "planner generated native printf matrix matches shell bytes status and stderr" {
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const data_classes = [_][]const u8{
        "",
        "-leading",
        "-h",
        "-V",
        "-",
        "100%",
        "\\x41",
        "printable ASCII",
        "caf\u{00e9}",
    };
    for ([_][]const u8{
        "x",
        "hello world",
        "hello\\n",
        "%%",
        "literal\\npercent:%%",
    }) |format| {
        const command = try buildPrintfCommand(alloc, format, &.{});
        defer alloc.free(command);
        try expectNativePrintfEquivalent(command, builtin.target.os.tag);
    }
    for ([_][]const u8{ "%s", "prefix:%s", "%s:suffix", "a\\n%%:%s" }) |format| {
        for (data_classes) |data| {
            const command = try buildPrintfCommand(alloc, format, &.{data});
            defer alloc.free(command);
            try expectNativePrintfEquivalent(command, builtin.target.os.tag);
        }
    }
    for (data_classes) |first| {
        for (data_classes) |second| {
            const command = try buildPrintfCommand(alloc, "%s:%s", &.{ first, second });
            defer alloc.free(command);
            try expectNativePrintfEquivalent(command, builtin.target.os.tag);
        }
    }
}

test "planner native ls policy preserves reviewed target behavior" {
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "file", .{ .truncate = true });
    try file.writeStreamingAll(std.testing.io, "file");
    file.close(std.testing.io);
    try tmp.dir.createDir(std.testing.io, "real-dir", .default_dir);
    var inside = try tmp.dir.createFile(std.testing.io, "real-dir/inside", .{ .truncate = true });
    try inside.writeStreamingAll(std.testing.io, "inside");
    inside.close(std.testing.io);
    var option_looking = try tmp.dir.createFile(std.testing.io, "-option-looking", .{ .truncate = true });
    option_looking.close(std.testing.io);
    var hostile = try tmp.dir.createFile(std.testing.io, "\x1bhostile", .{ .truncate = true });
    hostile.close(std.testing.io);
    try tmp.dir.symLink(std.testing.io, "file", "file-link", .{ .is_directory = false });
    try tmp.dir.symLink(std.testing.io, "real-dir", "dir-link", .{ .is_directory = true });

    const cwd = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin:/bin");
    try environment.put("LC_ALL", "C");
    try environment.put("LANG", "C");

    const Case = struct {
        command: []const u8,
        expected_stdout: ?[]const u8 = null,
        succeeds: bool = true,
    };
    const cases = [_]Case{
        .{ .command = "ls real-dir", .expected_stdout = "inside\n" },
        .{ .command = "ls file-link", .expected_stdout = "file-link\n" },
        .{ .command = "ls dir-link", .expected_stdout = "inside\n" },
        .{ .command = "ls -d dir-link", .expected_stdout = "dir-link\n" },
        .{ .command = "ls -F file-link dir-link", .expected_stdout = "dir-link@\nfile-link@\n" },
        .{ .command = "ls -- -option-looking", .expected_stdout = "-option-looking\n" },
        .{ .command = "ls missing", .succeeds = false },
    };
    for (cases) |case| {
        var admission = try expectDirect(case.command, builtin.target.os.tag);
        defer admission.deinit(alloc);
        const stage = admission.direct_read_only.stages[0];
        const result = try std.process.run(alloc, std.testing.io, .{
            .argv = stage.argv,
            .cwd = .{ .path = cwd },
            .environ_map = &environment,
        });
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);

        const succeeded = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        try std.testing.expectEqual(case.succeeds, succeeded);
        if (case.expected_stdout) |expected| {
            try std.testing.expectEqualStrings(expected, result.stdout);
            try std.testing.expectEqualStrings("", result.stderr);
        } else {
            try std.testing.expect(result.stderr.len > 0);
        }
    }

    var hostile_failure = try expectDirect("ls '\x1bmissing'", builtin.target.os.tag);
    defer hostile_failure.deinit(alloc);
    const hostile_failure_result = try std.process.run(alloc, std.testing.io, .{
        .argv = hostile_failure.direct_read_only.stages[0].argv,
        .cwd = .{ .path = cwd },
        .environ_map = &environment,
    });
    defer alloc.free(hostile_failure_result.stdout);
    defer alloc.free(hostile_failure_result.stderr);
    try std.testing.expectEqualStrings("", hostile_failure_result.stdout);
    try std.testing.expect(hostile_failure_result.stderr.len > 0);
    try std.testing.expect(std.mem.findScalar(u8, hostile_failure_result.stderr, 0x1b) == null);

    var bare = try expectDirect("ls", builtin.target.os.tag);
    defer bare.deinit(alloc);
    const bare_result = try std.process.run(alloc, std.testing.io, .{
        .argv = bare.direct_read_only.stages[0].argv,
        .cwd = .{ .path = cwd },
        .environ_map = &environment,
    });
    defer alloc.free(bare_result.stdout);
    defer alloc.free(bare_result.stderr);
    try std.testing.expectEqualStrings("", bare_result.stderr);
    try std.testing.expect(std.mem.find(u8, bare_result.stdout, "?hostile\n") != null);
    try std.testing.expect(std.mem.findScalar(u8, bare_result.stdout, 0x1b) == null);
    for ([_][]const u8{ "-option-looking\n", "dir-link\n", "file\n", "file-link\n", "real-dir\n" }) |entry| {
        try std.testing.expect(std.mem.find(u8, bare_result.stdout, entry) != null);
    }

    var numeric = try expectDirect("ls -l file", builtin.target.os.tag);
    defer numeric.deinit(alloc);
    const numeric_stage = numeric.direct_read_only.stages[0];
    const expected_numeric_argv = [_][]const u8{ "/bin/ls", "-q", "-n", "--", "file" };
    try std.testing.expectEqual(expected_numeric_argv.len, numeric_stage.argv.len);
    for (expected_numeric_argv, numeric_stage.argv) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    const numeric_result = try std.process.run(alloc, std.testing.io, .{
        .argv = numeric_stage.argv,
        .cwd = .{ .path = cwd },
        .environ_map = &environment,
    });
    defer alloc.free(numeric_result.stdout);
    defer alloc.free(numeric_result.stderr);
    try std.testing.expectEqualStrings("", numeric_result.stderr);
    try std.testing.expect(std.mem.endsWith(u8, numeric_result.stdout, " file\n"));
    var fields = std.mem.tokenizeScalar(u8, numeric_result.stdout, ' ');
    _ = fields.next() orelse return error.TestExpectedEqual;
    _ = fields.next() orelse return error.TestExpectedEqual;
    const owner = fields.next() orelse return error.TestExpectedEqual;
    const group = fields.next() orelse return error.TestExpectedEqual;
    _ = try std.fmt.parseInt(u64, owner, 10);
    _ = try std.fmt.parseInt(u64, group, 10);
}

test "planner bounds ls operands at sixty four" {
    var accepted: std.ArrayList(u8) = .empty;
    defer accepted.deinit(std.testing.allocator);
    try accepted.appendSlice(std.testing.allocator, "ls");
    for (0..64) |index| {
        var buffer: [32]u8 = undefined;
        const operand = try std.mem.print(&buffer, " path-{d}", .{index});
        try accepted.appendSlice(std.testing.allocator, operand);
    }

    var direct = try expectDirect(accepted.items, .linux);
    direct.deinit(std.testing.allocator);

    try accepted.appendSlice(std.testing.allocator, " overflow");
    try expectApproval(accepted.items, false, .linux, .unsupported_argument);
}

const parity_programs = [_][]const u8{
    "printf", "pwd",  "ls",    "wc",  "cat", "head", "tail", "grep",
    "git",    "node", "which", "npm", "bun", "pnpm", "yarn", "zig",
    "fx",
};

/// Builtins that a function can replace in every shell here, including bash
/// in POSIX mode, which is `/bin/sh` on macOS.
const parity_guarded_builtins = [_][]const u8{
    "kill",    "ulimit", "umask", "cd", "command", "builtin", "hash", "alias",
    "unalias", "wait",   "fg",    "bg", "jobs",    "fc",      "read",
};

/// Special builtins that bash and zsh, outside POSIX mode, also let a
/// function replace.
const parity_guarded_special_builtins = [_][]const u8{
    "enable", "disable", "disown", "suspend", "history", "logout",
    "pushd",  "popd",    "source", "exec",    "eval",    "trap",
};

const ParityShell = struct {
    name: []const u8,
    paths: []const []const u8,
    flags: []const []const u8,
    guards_special_builtins: bool,
    /// Runs before anything else in the script. fx turns off zsh's `equals`
    /// and `nomatch` options before every command (`zsh_command_prelude` in
    /// `src/core/terminal/shell_resolver.zig`), so zsh here does too.
    prelude: []const u8 = "",
};

/// `/bin/sh` is dash on Debian and Ubuntu and bash in POSIX mode on macOS,
/// so dash is listed on its own as well.
const parity_shells = [_]ParityShell{
    .{ .name = "sh", .paths = &.{"/bin/sh"}, .flags = &.{"-c"}, .guards_special_builtins = false },
    .{ .name = "dash", .paths = &.{ "/bin/dash", "/usr/bin/dash" }, .flags = &.{"-c"}, .guards_special_builtins = false },
    .{
        .name = "bash",
        .paths = &.{ "/bin/bash", "/usr/bin/bash" },
        .flags = &.{ "--norc", "--noprofile", "-c" },
        .guards_special_builtins = true,
    },
    .{
        .name = "zsh",
        .paths = &.{ "/bin/zsh", "/usr/bin/zsh" },
        .flags = &.{ "-f", "-c" },
        .guards_special_builtins = true,
        .prelude = "\\builtin unsetopt equals nomatch\n",
    },
};

const parity_recorder = "#!/bin/sh\nprintf '%s\\0' \"$#\" \"$@\" >> \"$FX_PARITY_LOG\"\n";

const ParityExpectation = struct {
    /// Each stage's words, program first. Pipeline stages run at the same time,
    /// so their records can interleave.
    stages: []const []const []const u8,
};

const ParityRun = struct {
    term: std.process.Child.Term,
    /// One record per program call: its name, then its arguments.
    records: []const []const []const u8,
    stderr: []const u8,
    /// Files the command left in its empty working directory.
    created: []const []const u8,
};

const ParityMode = enum { must_run_without_review, if_run_without_review };

/// What fx parsed when the direct planner accepts `command`. Empty when it
/// sends `command` to review. Allocates from `arena`.
fn parityExpectations(arena: std.mem.Allocator, command: []const u8) ![]const ParityExpectation {
    var expectations: std.ArrayList(ParityExpectation) = .empty;
    const admission = try planWithGit(arena, command, "/workspace", false, @import("builtin").target.os.tag, test_git, null);
    if (admission == .direct_read_only) {
        // Splits the way `planWithGit` does: one stage per pipeline segment.
        const segments = try command_lex.pipe_segments(arena, std.mem.trim(u8, command, command_lex.whitespace));
        var stages: std.ArrayList([]const []const u8) = .empty;
        for (segments) |segment| {
            const argv = try command_lex.tokenize_argv(arena, segment.text);
            try stages.append(arena, try parityWords(arena, argv.tokens));
        }
        try expectations.append(arena, .{ .stages = stages.items });
    }
    return expectations.items;
}

fn parityWords(arena: std.mem.Allocator, tokens: []const command_lex.ArgvToken) ![]const []const u8 {
    const words = try arena.alloc([]const u8, tokens.len);
    for (tokens, words) |token, *word| word.* = token.value;
    return words;
}

fn checkShellParity(command: []const u8, mode: ParityMode) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expectations = try parityExpectations(arena, command);
    if (expectations.len == 0) {
        if (mode == .if_run_without_review) return;
        // The failure output names the command fx reviews.
        std.testing.expectEqualStrings(
            try arena.print("fx runs without review: {s}", .{command}),
            try arena.print("fx reviews: {s}", .{command}),
        ) catch {};
        return error.TestExpectedReviewFreeCommand;
    }
    for (parity_shells) |shell| {
        const path = try parityShellPath(shell) orelse continue;
        const run = try runParityShell(arena, path, shell, command);
        for (expectations) |expectation| {
            try expectParity(arena, expectation, run, shell.name, command);
        }
    }
}

/// Finds the shell, or returns null to skip it. The Linux unit test job and
/// the nightly Fuzz workflow install every shell and set
/// `FX_TEST_SHELL_PARITY_ALL_SHELLS`, so a missing shell there fails instead of
/// quietly narrowing the check. Tests read the process environment from
/// `std.testing.environ`, since fx's own environment is never set up in them.
fn parityShellPath(shell: ParityShell) !?[]const u8 {
    for (shell.paths) |path| {
        std.Io.Dir.accessAbsolute(std.testing.io, path, .{}) catch continue;
        return path;
    }
    var environ = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer environ.deinit();
    if (missingShellFails(environ.get("FX_TEST_SHELL_PARITY_ALL_SHELLS"))) {
        // The failure output names the path where the shell was expected.
        std.testing.expectEqualStrings(shell.paths[0], "") catch {};
        return error.TestShellParityShellMissing;
    }
    return null;
}

/// Whether `raw`, the value of `FX_TEST_SHELL_PARITY_ALL_SHELLS`, makes a
/// missing shell fail the check instead of skipping it. Only an on value such
/// as `1` turns it on.
fn missingShellFails(raw: ?[]const u8) bool {
    return env_settings.testSwitchOn(raw);
}

test "only an on value fails a missing parity shell" {
    try std.testing.expect(!missingShellFails(null));
    try std.testing.expect(!missingShellFails("0"));
    try std.testing.expect(!missingShellFails(""));
    try std.testing.expect(!missingShellFails("false"));
    try std.testing.expect(missingShellFails("1"));
}

fn runParityShell(
    arena: std.mem.Allocator,
    shell_path: []const u8,
    shell: ParityShell,
    command: []const u8,
) !ParityRun {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "cwd", "empty", "home" }) |name| try tmp.dir.createDirPath(io, name);
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, ".");
    const recorder = try std.Io.Dir.path.join(arena, &.{ root, "record" });
    {
        var file = try tmp.dir.createFile(io, "record", .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, parity_recorder);
        try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o700));
    }

    var script: std.ArrayList(u8) = .empty;
    // Before the functions, since one of them replaces `builtin`.
    try script.appendSlice(arena, shell.prelude);
    try appendParityFunctions(&script, arena, recorder, &parity_programs);
    try appendParityFunctions(&script, arena, recorder, &parity_guarded_builtins);
    if (shell.guards_special_builtins) {
        try appendParityFunctions(&script, arena, recorder, &parity_guarded_special_builtins);
    }
    try script.appendSlice(arena, command);
    try script.append(arena, '\n');

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", try std.Io.Dir.path.join(arena, &.{ root, "empty" }));
    try environ.put("HOME", try std.Io.Dir.path.join(arena, &.{ root, "home" }));
    try environ.put("FX_PARITY_LOG", try std.Io.Dir.path.join(arena, &.{ root, "log" }));

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, shell_path);
    try argv.appendSlice(arena, shell.flags);
    try argv.append(arena, script.items);
    const result = try std.process.run(arena, io, .{
        .argv = argv.items,
        .cwd = .{ .path = try std.Io.Dir.path.join(arena, &.{ root, "cwd" }) },
        .environ_map = &environ,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });

    const log = tmp.dir.readFileAlloc(io, "log", arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var created: std.ArrayList([]const u8) = .empty;
    var cwd = try tmp.dir.openDir(io, "cwd", .{ .iterate = true });
    defer cwd.close(io);
    var entries = cwd.iterate();
    while (try entries.next(io)) |entry| try created.append(arena, try arena.dupe(u8, entry.name));

    return .{
        .term = result.term,
        .records = try parseParityLog(arena, log),
        .stderr = result.stderr,
        .created = created.items,
    };
}

fn appendParityFunctions(
    script: *std.ArrayList(u8),
    arena: std.mem.Allocator,
    recorder: []const u8,
    names: []const []const u8,
) !void {
    for (names) |name| {
        try script.appendSlice(arena, name);
        try script.appendSlice(arena, "() { ");
        try appendShellSingleQuoted(script, arena, recorder);
        try script.append(arena, ' ');
        try script.appendSlice(arena, name);
        try script.appendSlice(arena, " \"$@\"; }\n");
    }
}

/// Each record is a count, then that many fields: the program's name and
/// its arguments. Every field ends with a NUL.
fn parseParityLog(arena: std.mem.Allocator, log: []const u8) ![]const []const []const u8 {
    var records: std.ArrayList([]const []const u8) = .empty;
    if (log.len == 0) return records.items;
    if (log[log.len - 1] != 0) return error.TestTruncatedParityLog;
    var fields = std.mem.splitScalar(u8, log[0 .. log.len - 1], 0);
    while (fields.next()) |count_text| {
        const record = try arena.alloc([]const u8, try std.fmt.parseInt(usize, count_text, 10));
        for (record) |*field| field.* = fields.next() orelse return error.TestTruncatedParityLog;
        try records.append(arena, record);
    }
    return records.items;
}

fn expectParity(
    arena: std.mem.Allocator,
    expectation: ParityExpectation,
    run: ParityRun,
    shell_name: []const u8,
    command: []const u8,
) !void {
    const expected = try sortedParityRecords(arena, expectation.stages);
    const actual = try sortedParityRecords(arena, run.records);
    const exited_cleanly = switch (run.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (exited_cleanly and run.created.len == 0 and sameParityRecords(expected, actual)) return;

    // The failure output shows what fx parsed against what the shell ran.
    const term = switch (run.term) {
        .exited => |code| try arena.print("exited {d}", .{code}),
        else => try arena.print("{any}", .{run.term}),
    };
    std.testing.expectEqualStrings(
        try parityReport(arena, shell_name, command, expected, "exited 0", "", &.{}),
        try parityReport(arena, shell_name, command, actual, term, run.stderr, run.created),
    ) catch {};
    return error.TestShellParityMismatch;
}

/// One parity run as text: each record on its own line, then how the shell
/// ended and anything it created.
fn parityReport(
    arena: std.mem.Allocator,
    shell_name: []const u8,
    command: []const u8,
    records: []const []const []const u8,
    term: []const u8,
    stderr: []const u8,
    created: []const []const u8,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.print("{s} for: {s}\n", .{ shell_name, command });
    for (records) |record| {
        try writer.writeByte('[');
        for (record, 0..) |field, index| {
            try writer.print("{s}\"{f}\"", .{ if (index == 0) "" else " ", std.zig.fmtString(field) });
        }
        try writer.writeAll("]\n");
    }
    try writer.print("term: {s}\nstderr: {s}\n", .{ term, stderr });
    for (created) |name| try writer.print("created: {s}\n", .{name});
    return out.written();
}

fn sortedParityRecords(
    arena: std.mem.Allocator,
    records: []const []const []const u8,
) ![]const []const []const u8 {
    const sorted = try arena.dupe([]const []const u8, records);
    std.mem.sort([]const []const u8, sorted, {}, parityRecordLessThan);
    return sorted;
}

fn parityRecordLessThan(_: void, lhs: []const []const u8, rhs: []const []const u8) bool {
    for (lhs[0..@min(lhs.len, rhs.len)], rhs[0..@min(lhs.len, rhs.len)]) |left, right| {
        switch (std.mem.order(u8, left, right)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    return lhs.len < rhs.len;
}

fn sameParityRecords(expected: []const []const []const u8, actual: []const []const []const u8) bool {
    if (expected.len != actual.len) return false;
    for (expected, actual) |expected_record, actual_record| {
        if (expected_record.len != actual_record.len) return false;
        for (expected_record, actual_record) |expected_field, actual_field| {
            if (!std.mem.eql(u8, expected_field, actual_field)) return false;
        }
    }
    return true;
}

/// Every form of command that fx runs without review. Each must still be
/// review-free and must run in every shell exactly as fx parsed it.
const parity_review_free_commands = [_][]const u8{
    "git status",
    "git status -s",
    "git status -sb",
    "git status --short",
    "git status --short --branch",
    "git status --porcelain",
    "git status --short src",
    "git status --short -- src",
    "git   status",
    "pwd",
    "pwd -P",
    "ls",
    "ls -la",
    "ls -1 src",
    "ls -- -dashed",
    "ls 'with space'",
    "wc -l",
    "cat",
    "head",
    "head -n 5",
    "tail -n 20",
    "git diff",
    "git log -n 5",
    "printf 'hello\\n'",
    "ls | wc -l",
    "printf x | cat",
    "git log -n 5 | head -n 3",
};

/// Near misses that fx may or may not run without review. When it does,
/// they must still run as fx parsed them.
const parity_probe_commands = [_][]const u8{
    "node -v",
    "npm test",
    "zig build",
    "which sh",
    "fx session current",
    "ls && pwd",
    "git status 2>&1",
    "git remote -v",
    "git worktree list",
    "git worktree list --porcelain",
    "git fetch",
    "git fetch origin main",
    "git fetch --all --tags",
    "git fetch --depth=1 origin main",
    "git fetch -q origin -- main",
    "git fetch https://example.com/repository main",
    "git status && npm test",
    "git fetch 2>&1 && git status",
    "git fetch '&&' git status",
    "git fetch \\&\\& git status --prune",
    "npm test \\&\\& npm run build",
    "npm test &\\&",
    "npm test \\&&",
    "npm run =ls",
    "which =node",
    "git status #note",
    "npm run a#b",
    "git fetch ^x .",
    "git fetch --prun#e",
    "npm install react@^18",
    "npm test x##",
    "ls ^x",
    "git status&&npm test",
    "npm run build 2> &1",
    "npm run x\\ y",
    "npm run \"a\\\"b\"",
    "zig build -Dname=value",
    "npm run !x",
    "git fetch origin +main:main",
    "npm run x,y",
    "npm run %x",
    "npm run ^x",
    "ls =x",
    "ls '#x'",
    "printf '%s' '&&'",
    "npm run 'a''b'",
    "npm run \"\"",
    "npm run ''",
    "git status ''",
    "npm run é",
    "grep -n needle file.txt",
    "grep 'two words' file.txt",
    "git diff --stat",
    "printf '%s\\n' a b",
};

test "shell parity: fx runs every review-free command form as sh, dash, bash, and zsh parse it" {
    const os = @import("builtin").target.os.tag;
    if (os != .macos and os != .linux) return error.SkipZigTest;
    var failures: usize = 0;
    for (parity_review_free_commands) |command| {
        checkShellParity(command, .must_run_without_review) catch |err| switch (err) {
            error.TestExpectedReviewFreeCommand, error.TestShellParityMismatch => failures += 1,
            else => return err,
        };
    }
    for (parity_probe_commands) |command| {
        checkShellParity(command, .if_run_without_review) catch |err| switch (err) {
            error.TestShellParityMismatch => failures += 1,
            else => return err,
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

/// Program words that start a generated stage, weighted toward commands fx
/// runs without review.
const parity_stage_starts = [_][]const u8{
    "node -v",  "which",   "git status",         "git remote -v", "git worktree list", "git fetch",
    "git diff", "git log", "npm install",        "npm test",      "npm run",           "npm ci",
    "bun test", "bun run", "pnpm install",       "pnpm run",      "yarn run",          "zig build",
    "pwd",      "ls",      "wc -l",              "cat",           "head -n 3",         "tail",
    "grep",     "printf",  "fx session current",
};

/// Pieces of generated words. None contains `/` or a builtin's name, so a
/// stage the shell reads differently cannot reach a real program.
const parity_fragments = [_][]const u8{
    "a",       "build", "src",    "x.txt", "-n",    "-l",   "--",   "--flag",
    "--o=v",   "-Dx=1", "=x",     "x=",    "#",     "#x",   "a#b",  "'q s'",
    "\"d q\"", "''",    "\"\"",   "'",     "\"",    "\\",   "\\ ",  "\\#",
    "&&",      "'&&'",  "\"&&\"", "&",     "|",     "||",   "2>&1", ">",
    "<",       ">>",    "2>",     ";",     "$x",    "${x}", "`x`",  "$(x)",
    "*",       "?",     "[a]",    "~",     "{a,b}", "(x)",  "!",    "!x",
    "%",       "^",     ",",      ":",     "@",     "+",    "\t",   "\u{e9}",
    "\u{a0}",  "\x1b",  "\\&\\&", "\\&",   "^x",    "x#",   "x##",  "--json",
    "--tail=", "3",     "--tail",
};

fn writeParityCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const joiner: []const u8 = if (smith.boolWeighted(1, 1)) " && " else " | ";
    const stage_count = smith.valueRangeAtMost(u8, 1, 4);
    for (0..stage_count) |stage| {
        if (stage > 0) try out.writeAll(joiner);
        try out.writeAll(parity_stage_starts[smith.index(parity_stage_starts.len)]);
        for (0..smith.valueRangeAtMost(u8, 0, 4)) |_| {
            try out.writeByte(if (smith.boolWeighted(7, 1)) ' ' else '\t');
            for (0..smith.valueRangeAtMost(u8, 1, 3)) |_| {
                if (smith.boolWeighted(1, 7)) {
                    try out.writeAll(parity_fragments[smith.index(parity_fragments.len)]);
                    continue;
                }
                var raw: [8]u8 = undefined;
                for (raw[0..smith.slice(&raw)]) |byte| {
                    // No letters, so raw bytes cannot spell a program or
                    // builtin; no `/`, so they cannot name a path to one.
                    const safe = !std.ascii.isAlphabetic(byte) and byte != '/' and byte != 0;
                    try out.writeByte(if (safe) byte else '_');
                }
            }
        }
    }
}

fn fuzzShellParity(_: void, smith: *std.testing.Smith) !void {
    const os = @import("builtin").target.os.tag;
    if (os != .macos and os != .linux) return error.SkipZigTest;
    var buffer: [512]u8 = undefined;
    var command: std.Io.Writer = .fixed(&buffer);
    writeParityCommand(smith, &command) catch |err| switch (err) {
        // A full buffer ends the command early, which is still a command.
        error.WriteFailed => {},
    };
    try checkShellParity(command.buffered(), .if_run_without_review);
}

test "shell parity holds for generated commands" {
    try std.testing.fuzz({}, fuzzShellParity, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").shell_parity.*),
    });
}

test "harden auto git routing: planGitStatus admits -sb and pathspecs and rejects unsafe forms" {
    for ([_][]const u8{
        "git status",
        "git status --short",
        "git status -s",
        "git status -sb",
        "git status --porcelain",
        "git status --short f.txt",
        "git status --short -- f.txt",
    }) |command| {
        var admission = try expectDirect(command, .linux);
        defer admission.deinit(std.testing.allocator);
    }
    var sb = try expectDirect("git status -sb f.txt", .linux);
    defer sb.deinit(std.testing.allocator);
    const argv = sb.direct_read_only.stages[0].argv;
    try std.testing.expectEqualStrings("--short", argv[argv.len - 4]);
    try std.testing.expectEqualStrings("--branch", argv[argv.len - 3]);
    try std.testing.expectEqualStrings("--", argv[argv.len - 2]);
    try std.testing.expectEqualStrings("f.txt", argv[argv.len - 1]);

    for ([_][]const u8{
        "git status -bs",
        "git status -u",
        "git status --porcelain=v2",
        "git status --ignored",
        "git status --",
        "git status -v",
        "git status -vv",
        "git status --verbose",
        "git status --short f.txt -v",
        "git status -",
        "git status f.txt -",
        "git status ''",
        "git status -- ''",
        "git status ':(glob)*.txt'",
        "git status -- ':(top)f.txt'",
        "git status :!f.txt",
    }) |command| {
        try expectApproval(command, false, .linux, .unsupported_argument);
    }
}

test "harden auto git routing: planGitStatus enforces 64-path cap and checked_git_cwd" {
    const alloc = std.testing.allocator;
    var ok_cmd: std.Io.Writer.Allocating = .init(alloc);
    defer ok_cmd.deinit();
    try ok_cmd.writer.writeAll("git status --short");
    for (0..max_git_pathspecs) |idx| try ok_cmd.writer.print(" f{d}.txt", .{idx});
    var ok_adm = try expectDirect(ok_cmd.written(), .linux);
    defer ok_adm.deinit(alloc);
    try std.testing.expectEqualStrings("f63.txt", ok_adm.direct_read_only.stages[0].argv[ok_adm.direct_read_only.stages[0].argv.len - 1]);
    try std.testing.expect(!ok_adm.direct_read_only.has_git_filter);

    try ok_cmd.writer.writeAll(" f64.txt");
    try expectApproval(ok_cmd.written(), false, .linux, .unsupported_argument);

    // checked_git_cwd is true only when safe_git actually returned ready.
    var checked = false;
    var v_adm = try planWithGit(alloc, "git status -v", "/workspace", false, .linux, test_git, &checked);
    v_adm.deinit(alloc);
    try std.testing.expect(checked);

    var pipe_adm = try planWithGit(alloc, "wc file | git status", "/workspace", false, .linux, test_git, &checked);
    pipe_adm.deinit(alloc);
    try std.testing.expect(!checked);

    const refused: GitSource = .{ .fixed = .{ .refused = .repo_config_unavailable } };
    var ref_adm = try planWithGit(alloc, "git status", "/workspace", false, .linux, refused, &checked);
    ref_adm.deinit(alloc);
    try std.testing.expect(!checked);

    const filtered: GitSource = .{ .fixed = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{}, .has_filter = true } } };
    var flt_adm = try planWithGit(alloc, "git status", "/workspace", false, .linux, filtered, &checked);
    defer flt_adm.deinit(alloc);
    try std.testing.expect(checked);
    try std.testing.expect(flt_adm.direct_read_only.has_git_filter);
}

test "harden auto git routing: isRepoUnsafeRefusal classifies every safe_git.Refusal exhaustively" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer setGitPreparedForTest(null);

    inline for (@typeInfo(safe_git.Refusal).@"enum".field_values) |field_value| {
        const reason: safe_git.Refusal = @fromBackingInt(@intCast(field_value));
        const expected_unsafe = switch (reason) {
            .repo_config_unavailable,
            .unsupported_filter_name,
            .repository_mismatch,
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
        try std.testing.expectEqual(expected_unsafe, isRepoUnsafeRefusal(reason));
        setGitPreparedForTest(.{ .refused = reason });
        try std.testing.expectEqual(!expected_unsafe, try isGitRepoSafe(arena, "/ws"));

        var checked = false;
        const source: GitSource = .{ .fixed = .{ .refused = reason } };
        var status_adm = try planWithGit(alloc, "git status", "/ws", false, .linux, source, &checked);
        defer status_adm.deinit(alloc);
        try std.testing.expectEqual(ApprovalReason.unsafe_git, status_adm.approval_required);
        try std.testing.expectEqual(!expected_unsafe, checked);

        var commit_adm = try planWithGit(alloc, "git commit -m hi", "/ws", false, .linux, source, &checked);
        defer commit_adm.deinit(alloc);
        try std.testing.expectEqual(ApprovalReason.command_owned_input, commit_adm.approval_required);
    }
}

test "planGitLog omits default max-count and preserves explicit user counts across fuzzed flags" {
    const alloc = std.testing.allocator;
    const bare_commands = [_][]const u8{
        "git log",
        "git log --oneline",
        "git log --stat",
        "git log --shortstat",
        "git log --name-only",
        "git log --name-status",
        "git log --no-merges",
        "git log --decorate",
        "git log --decorate=short",
        "git log --decorate=no",
        "git log --oneline -- .",
        "git log -- a.txt b.txt",
    };
    for (bare_commands) |command| {
        var admission = try expectDirect(command, .linux);
        defer admission.deinit(alloc);
        for (admission.direct_read_only.stages[0].argv) |arg| {
            try std.testing.expect(!std.mem.eql(u8, arg, "-n"));
            try std.testing.expect(!std.mem.startsWith(u8, arg, "--max-count"));
        }
    }

    const flags = [_][]const u8{
        "--oneline",
        "--stat",
        "--shortstat",
        "--name-only",
        "--name-status",
        "--no-merges",
        "--decorate",
        "--decorate=short",
        "--decorate=no",
    };
    var prng = std.Random.DefaultPrng.init(0x6769_746c_6f67_3031);
    const rng = prng.random();
    var cmd_buf: std.ArrayList(u8) = .empty;
    defer cmd_buf.deinit(alloc);
    var num_buf: [32]u8 = undefined;

    for (0..2_000) |_| {
        cmd_buf.clearRetainingCapacity();
        try cmd_buf.appendSlice(alloc, "git log");
        const count_flags = rng.intRangeAtMost(usize, 0, 4);
        for (0..count_flags) |_| {
            try cmd_buf.append(alloc, ' ');
            try cmd_buf.appendSlice(alloc, flags[rng.uintLessThan(usize, flags.len)]);
        }
        const mode = rng.uintLessThan(u8, 4);
        var expected_n: ?[]const u8 = null;
        var expected_max: ?[]const u8 = null;
        if (mode == 1) {
            const k = rng.intRangeAtMost(usize, 0, max_git_log_count);
            expected_n = std.mem.print(&num_buf, "{d}", .{k}) catch unreachable;
            try cmd_buf.appendSlice(alloc, " -n ");
            try cmd_buf.appendSlice(alloc, expected_n.?);
        } else if (mode == 2) {
            const k = rng.intRangeAtMost(usize, 0, max_git_log_count);
            expected_max = std.mem.print(&num_buf, "--max-count={d}", .{k}) catch unreachable;
            try cmd_buf.append(alloc, ' ');
            try cmd_buf.appendSlice(alloc, expected_max.?);
        } else if (mode == 3) {
            const k = max_git_log_count + 1 + rng.uintLessThan(usize, 5_000);
            const over = std.mem.print(&num_buf, " --max-count={d}", .{k}) catch unreachable;
            try cmd_buf.appendSlice(alloc, over);
            try expectApproval(cmd_buf.items, false, .linux, .unsupported_argument);
            continue;
        }
        if (rng.boolean()) try cmd_buf.appendSlice(alloc, " -- .");

        var admission = try expectDirect(cmd_buf.items, .macos);
        defer admission.deinit(alloc);
        const argv = admission.direct_read_only.stages[0].argv;
        var saw_n: usize = 0;
        var saw_max: usize = 0;
        var saw_no_ext_diff = false;
        var saw_color_never = false;
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];
            if (std.mem.eql(u8, arg, "--no-ext-diff")) saw_no_ext_diff = true;
            if (std.mem.eql(u8, arg, "--color=never")) saw_color_never = true;
            if (std.mem.eql(u8, arg, "-n")) {
                saw_n += 1;
                try std.testing.expect(i + 1 < argv.len);
                try std.testing.expectEqualStrings(expected_n.?, argv[i + 1]);
            } else if (std.mem.startsWith(u8, arg, "--max-count")) {
                saw_max += 1;
                try std.testing.expectEqualStrings(expected_max.?, arg);
            }
        }
        try std.testing.expect(saw_no_ext_diff and saw_color_never);
        try std.testing.expectEqual(@as(usize, @intFromBool(expected_n != null)), saw_n);
        try std.testing.expectEqual(@as(usize, @intFromBool(expected_max != null)), saw_max);
    }
}

test "planWithGit sets has_git_content_read iff any stage is git diff or git log" {
    const alloc = std.testing.allocator;
    const Stage = struct { cmd: []const u8, is_content: bool };
    const stages = [_]Stage{
        .{ .cmd = "git status", .is_content = false },
        .{ .cmd = "git status --short", .is_content = false },
        .{ .cmd = "git status -sb", .is_content = false },
        .{ .cmd = "git status --porcelain", .is_content = false },
        .{ .cmd = "git diff", .is_content = true },
        .{ .cmd = "git diff --stat", .is_content = true },
        .{ .cmd = "git diff --cached", .is_content = true },
        .{ .cmd = "git log", .is_content = true },
        .{ .cmd = "git log -n 3 --oneline", .is_content = true },
        .{ .cmd = "pwd", .is_content = false },
        .{ .cmd = "wc -l", .is_content = false },
    };

    var prng = std.Random.DefaultPrng.init(0x6769_7463);
    const rng = prng.random();
    var cmd_buf: std.ArrayList(u8) = .empty;
    defer cmd_buf.deinit(alloc);

    for (0..300) |_| {
        cmd_buf.clearRetainingCapacity();
        const count = 1 + rng.uintLessThan(usize, 3);
        var expect_content = false;
        for (0..count) |i| {
            if (i > 0) try cmd_buf.appendSlice(alloc, " | ");
            const s = stages[rng.uintLessThan(usize, stages.len)];
            try cmd_buf.appendSlice(alloc, s.cmd);
            expect_content = expect_content or s.is_content;
        }
        const has_filter = rng.boolean();
        const src: GitSource = .{
            .fixed = .{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{}, .has_filter = has_filter } },
        };
        var admission = try planWithGit(alloc, cmd_buf.items, "/workspace", false, .linux, src, null);
        defer admission.deinit(alloc);
        try std.testing.expect(admission == .direct_read_only);
        try std.testing.expectEqual(expect_content, admission.direct_read_only.has_git_content_read);
    }

    // Explicit edge pipelines and refused repository.
    for ([_]struct { cmd: []const u8, want: bool }{
        .{ .cmd = "git status | git status", .want = false },
        .{ .cmd = "git status | git diff", .want = true },
        .{ .cmd = "git diff | git status", .want = true },
        .{ .cmd = "git status | git log -n 1", .want = true },
    }) |case| {
        var admission = try planWithGit(alloc, case.cmd, "/workspace", false, .linux, test_git, null);
        defer admission.deinit(alloc);
        try std.testing.expectEqual(case.want, admission.direct_read_only.has_git_content_read);
    }
    const refused: GitSource = .{ .fixed = .{ .refused = .repo_config_unavailable } };
    try std.testing.expectEqual(
        ApprovalReason.unsafe_git,
        (try planWithGit(alloc, "git diff", "/workspace", false, .linux, refused, null)).approval_required,
    );
}
