const std = @import("std");
const command_lex = @import("command_lex.zig");
const env_settings = @import("../config/env_settings.zig");
const packed_words = @import("../shared/packed_words.zig");
const safe_git = @import("safe_git.zig");

const max_command_bytes = 8 * 1024;
const max_ls_operands = 64;
const max_git_pathspecs = 64;
const max_git_target_dirs = 16;
const max_git_scan_depth = 4;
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
    return (os != .macos and os != .linux) or isPreparedRepoSafe(try prepareGit(arena, if (@import("builtin").is_test and git_prepared_for_test != null) cwd else (try safe_git.existingTargetDir(arena, cwd)) orelse return false));
}

const shell_prefixes = packed_words.pack(.{ "!", "if", "then", "else", "elif", "while", "until", "do", "nohup", "noglob", "nocorrect", "coproc" });
const shell_bins = packed_words.pack(.{ "sh", "bash", "zsh", "dash" });
const git_val_opts = packed_words.pack(.{ "-c", "--config-env", "--work-tree", "--namespace", "--super-prefix" });
const sudo_val_opts = packed_words.pack(.{ "-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "-T" });
const xargs_val_opts = packed_words.pack(.{ "-I", "-L", "-l", "-n", "-P", "-R", "-S", "-s", "-E", "-e", "-d", "-a", "-J" });
const wrappers = packed_words.pack(.{ "env", "command", "exec", "time", "nice", "stdbuf", "timeout", "sudo", "doas", "xargs", "builtin" });
const SubSpan = struct { start: usize, body: []const u8, bt: bool = false, dq: bool = false };
const CwdMark = struct { off: usize, cwd: []const u8, unc: bool, s: struct { cwds: []const []const u8 = &.{}, alt: []const []const u8 = &.{}, unc: bool = false, ov: bool = false, ht: bool = false } = .{} };

pub const GitTargetScan = struct {
    dirs: []const []const u8,
    /// True when the command exceeded length/depth/target limits or could not
    /// be tokenized completely; `dirs` still holds every folder found before
    /// stopping, and the caller must send the command to normal review (never
    /// treat it as review-free and never synthesize `resolved_cwd`).
    incomplete: bool = false,
    overflow: bool = false,
};

/// Deduplicated directories targeted by `git` in command position (cap 16, depth 4).
/// Keeps every folder discovered before stopping on length/depth/target limits
/// or unreadable syntax, sets `incomplete = true`, and never synthesizes
/// `resolved_cwd` for non-git commands. Memory belongs to `arena`.
pub fn collectGitTargetDirs(arena: std.mem.Allocator, command: []const u8, resolved_cwd: []const u8) std.mem.Allocator.Error!GitTargetScan {
    if (std.mem.trim(u8, command, command_lex.whitespace).len == 0) return .{ .dirs = &.{} };
    var col: GitTargetCollector = .{ .arena = arena, .resolved_cwd = try arena.dupe(u8, resolved_cwd) };
    col.s.cwds = try arena.dupe([]const u8, &.{col.resolved_cwd});
    try col.scan(command, col.resolved_cwd, false, 0);
    const dirs: []const []const u8 = if (col.len == 0) &.{} else try arena.dupe([]const u8, col.targets[0..col.len]);
    return .{ .dirs = dirs, .incomplete = col.incomplete, .overflow = col.t.overflow };
}

const GitTargetCollector = struct {
    arena: std.mem.Allocator,
    resolved_cwd: []const u8,
    targets: [max_git_target_dirs][]const u8 = undefined,
    len: usize = 0,
    incomplete: bool = false,
    s: @FieldType(CwdMark, "s") = .{},
    t: struct { overflow: bool = false, keep: bool = false, last_ht: bool = false, gd: struct { raw: []const u8 = "", flags: u2 = 0 } = .{} } = .{},

    noinline fn add(self: *GitTargetCollector, dir: []const u8) void {
        if (self.s.ov) self.t.overflow = true;
        pushDir(&self.targets, &self.len, dir, &self.t.overflow, &self.incomplete, false);
    }

    noinline fn stepDirs(self: *GitTargetCollector, bases: []const []const u8, raw: []const u8, p: []const u8, extra: []const []const u8, flags: u4) std.mem.Allocator.Error![]const []const u8 {
        var buf: [max_git_target_dirs][]const u8, var n: usize, const r = .{ undefined, 0, if (flags & 1 == 0) raw else if (std.mem.findScalar(u8, raw, '=')) |e| if (command_lex.byteAfterContinuations(raw, 0) != '\'' and command_lex.byteAfterContinuations(raw, 0) != '"') raw[command_lex.skipLineContinuations(raw, e + 1)..] else "" else "" };
        for ([_][]const []const u8{ bases, extra }, 0..) |xs, j| for (xs) |b| if (j == 1 or flags == 8 or !std.Io.Dir.path.isAbsolute(b)) pushDir(&buf, &n, b, &self.s.ov, &self.incomplete, false);
        const tilde = flags != 8 and p.len > 0 and p[0] == '~' and command_lex.byteAfterContinuations(r, 0) == '~';
        const home = if (tilde and !self.s.ht and (p.len == 1 or p[1] == '/')) safe_git.homeDir() else null;
        for ([_]struct { []const []const u8, []const u8, bool, bool }{ .{ &.{p}, "", tilde and home == null, true }, .{ &.{home orelse ""}, if (home != null) std.mem.trimStart(u8, p[1..], "/") else "", home != null, false }, .{ bases, p, !tilde or (flags & 2 != 0) or (p.len > 1 and p[1] == '/' and command_lex.byteAfterContinuations(r, command_lex.skipLineContinuations(r, 0) + 1) != '/'), false } }) |g| if (flags != 8 and g[2]) for (g[0]) |b| for ([_]u1{ 0, 1 }) |m| if (m == 0 or (g[1].len > 0 and (std.Io.Dir.path.isAbsolute(b) or std.Io.Dir.path.isAbsolute(g[1])) and (std.mem.eql(u8, b, "..") or std.mem.startsWith(u8, b, "../") or std.mem.endsWith(u8, b, "/..") or std.mem.find(u8, b, "/../") != null or std.mem.eql(u8, g[1], "..") or std.mem.startsWith(u8, g[1], "../") or std.mem.endsWith(u8, g[1], "/..") or std.mem.find(u8, g[1], "/../") != null))) pushDir(&buf, &n, if (g[1].len == 0 or (!std.Io.Dir.path.isAbsolute(b) and !std.Io.Dir.path.isAbsolute(g[1]))) b else if (m == 0) try std.Io.Dir.path.resolveAlloc(self.arena, &.{ b, g[1] }) else if (std.Io.Dir.path.isAbsolute(g[1])) g[1] else try safe_git.joinWithoutCollapsing(self.arena, b, g[1]), &self.s.ov, &self.incomplete, g[3]);
        if (flags & 4 != 0 and n > 1) self.s.ov = true;
        return self.arena.dupe([]const u8, buf[0..n]);
    }

    fn scan(self: *GitTargetCollector, command: []const u8, init_cwd: []const u8, init_unc: bool, depth: usize) std.mem.Allocator.Error!void {
        const saved = self.s;
        defer self.s = saved;
        if (depth > max_git_scan_depth) {
            self.incomplete = true;
            return;
        }
        var slice = command;
        if (slice.len > max_command_bytes) {
            self.incomplete = true;
            slice = slice[0..max_command_bytes];
        }
        const valid_len = validUtf8NoNulPrefixLen(slice);
        if (valid_len < slice.len) {
            self.incomplete = true;
            slice = slice[0..valid_len];
        }
        var spans: [32]SubSpan = undefined;
        var sl: usize = 0;
        const masked = try maskSubSpans(self.arena, slice, &spans, &sl);
        if (masked.incomplete) self.incomplete = true;
        const toks: []const command_lex.ArgvToken = if (command_lex.tokenize_argv(self.arena, masked.text)) |argv|
            argv.tokens
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                self.incomplete = true;
                break :blk &.{};
            },
        };
        var cwd = init_cwd;
        var unc = init_unc;
        var stack: [8]CwdMark = undefined;
        var sp: usize = 0;
        var marks: [16]CwdMark = undefined;
        var ml: usize = 0;
        var i: usize = 0;
        while (i < toks.len) {
            const t = toks[i];
            if (!t.quoted and t.value.len > 0 and t.value[0] == '#') {
                while (i + 1 < toks.len and !hasNewlineBetween(masked.text, toks[i].end, toks[i + 1].start)) i += 1;
                i += 1;
                continue;
            }
            if (!t.quoted and command_lex.isControlOperator(t.value)) {
                if (std.mem.eql(u8, t.value, "(") and sp < stack.len) {
                    stack[sp] = .{ .off = t.end, .cwd = cwd, .unc = unc, .s = self.s };
                    sp += 1;
                } else if (std.mem.eql(u8, t.value, "(")) {
                    sp += 1;
                    self.incomplete = true;
                    unc = true;
                } else if (std.mem.eql(u8, t.value, ")") and sp > stack.len) sp -= 1 else if (std.mem.eql(u8, t.value, ")") and sp > 0) {
                    sp -= 1;
                    cwd = stack[sp].cwd;
                    unc = stack[sp].unc;
                    self.s = stack[sp].s;
                    if (ml < marks.len) {
                        marks[ml] = .{ .off = t.end, .cwd = cwd, .unc = unc, .s = self.s };
                        ml += 1;
                    } else if (sl > 0) self.incomplete = true;
                }
                i += 1;
                continue;
            }
            var end = i + 1;
            while (end < toks.len and !hasNewlineBetween(masked.text, toks[end - 1].end, toks[end].start) and (toks[end].quoted or !command_lex.isControlOperator(toks[end].value))) end += 1;
            const sep_nl = end < toks.len and hasNewlineBetween(masked.text, toks[end - 1].end, toks[end].start);
            const sep = if (end < toks.len and !sep_nl and !toks[end].quoted) toks[end].value else "";
            var cd_dir: ?[]const u8 = null;
            var cd_dyn = false;
            const pre, self.t.keep = .{ self.s, unc or self.s.unc or !std.mem.eql(u8, sep, "&&") };
            try self.scanSimple(toks[i..end], cwd, unc, depth, &cd_dir, &cd_dyn);
            if (cd_dir == null or std.mem.eql(u8, sep, "|") or (sep.len == 0 and !sep_nl)) self.s = .{ .cwds = pre.cwds, .alt = pre.alt, .ov = pre.ov, .ht = self.s.ht, .unc = self.s.unc } else if (std.mem.eql(u8, sep, "&&") and !self.t.keep and !self.s.unc) self.s.alt = try self.stepDirs(pre.alt, "", "", pre.cwds, 8);
            if (!std.mem.eql(u8, sep, "&&")) self.s = .{ .cwds = if (self.s.alt.len > 0) try self.stepDirs(self.s.cwds, "", "", self.s.alt, 8) else self.s.cwds, .ov = self.s.ov, .ht = self.s.ht, .unc = self.s.unc or std.mem.eql(u8, sep, "||") or std.mem.eql(u8, sep, "&") };
            if (cd_dyn) unc = true else if (cd_dir) |d| if (!std.mem.eql(u8, sep, "|") and (sep.len > 0 or sep_nl)) {
                unc = unc or !std.mem.eql(u8, sep, "&&");
                cwd = d;
            };
            if (cd_dyn or cd_dir != null or self.s.ht != pre.ht or self.s.unc != pre.unc or self.s.cwds.ptr != pre.cwds.ptr) {
                if (ml < marks.len) {
                    marks[ml] = .{ .off = toks[end - 1].end, .cwd = cwd, .unc = unc, .s = self.s };
                    ml += 1;
                } else if (sl > 0) self.incomplete = true;
            }
            i = end;
        }
        const end_ht = self.s.ht;
        for (spans[0..sl]) |s| {
            var m: CwdMark = .{ .off = 0, .cwd = init_cwd, .unc = init_unc, .s = saved };
            for (marks[0..ml]) |x| m = if (x.off <= s.start) x else m;
            self.s = m.s;
            try self.scan(if (s.bt) try unescapeBacktick(self.arena, s.body, s.dq) else s.body, m.cwd, m.unc, depth + 1);
        }
        self.t.last_ht = end_ht;
    }

    noinline fn scanSimple(self: *GitTargetCollector, toks: []const command_lex.ArgvToken, cwd: []const u8, unc: bool, depth: usize, cd_dir: *?[]const u8, cd_dyn: *bool) std.mem.Allocator.Error!void {
        const cmd_cwd, var outer_ht = .{ cwd, self.s.ht };
        var cmd_unc = unc;
        var gd: ?[]const u8 = null;
        var gd_dyn = false;
        var in_env = false;
        var i: usize = 0;
        var base: []const u8 = "";
        defer self.s.ht = outer_ht or (self.s.ht and ((base.len == 0 and !in_env) or packed_words.contains(&packed_words.pack(.{ ":", ".", "source", "set", "shift", "eval", "exec", "export", "readonly", "unset", "local", "declare", "typeset", "return", "trap", "builtin" }), base)));
        while (nextWord(toks, &i)) |tok| {
            self.s.unc, cmd_unc = if (!tok.quoted and packed_words.contains(&packed_words.pack(.{ "if", "then", "else", "elif", "while", "until", "case", "for", "select" }), tok.value)) .{ true, true } else .{ self.s.unc, cmd_unc or self.s.unc };
            if (!tok.quoted and packed_words.contains(&shell_prefixes, tok.value)) continue;
            if (isEnvAssign(if (in_env) tok.value else tok.raw)) {
                if (std.mem.startsWith(u8, tok.value, "HOME") and (tok.value.len == 4 or std.mem.findScalar(u8, "=+?[", tok.value[4]) != null)) self.s.ht = true;
                if (std.mem.startsWith(u8, tok.value, "GIT_DIR=")) {
                    gd_dyn = hasDyn(tok.raw) or tok.value.len == 8;
                    if (!gd_dyn) gd = tok.value[8..];
                    if (!gd_dyn) self.t.gd = .{ .raw = tok.raw, .flags = 1 | (@as(u2, @intFromBool(in_env)) << 1) };
                }
                continue;
            }
            if (hasDyn(tok.raw)) {
                for (toks[i - 1 ..]) |a| outer_ht = outer_ht or (std.mem.startsWith(u8, a.value, "HOME") and (a.value.len == 4 or std.mem.findScalar(u8, "=+?[", a.value[4]) != null)) or (std.mem.startsWith(u8, a.raw, "HOME") and (a.raw.len == 4 or std.mem.findScalar(u8, "=+?[", a.raw[4]) != null)) or (std.mem.startsWith(u8, a.value, "-") and (std.mem.find(u8, a.value, "vHOME") != null or std.mem.findScalar(u8, a.value, 'n') != null)) or std.mem.find(u8, a.value, "=HOME") != null;
                for (self.s.cwds) |d| self.add(d);
                if (cmd_unc) self.add(self.resolved_cwd);
                self.incomplete = true;
                return;
            }
            base = if (std.mem.findScalar(u8, tok.value[0 .. std.mem.findScalar(u8, tok.value, '/') orelse tok.value.len], '=') != null and std.mem.findAny(u8, tok.raw[0 .. std.mem.findScalar(u8, tok.raw, '=') orelse 0], "'\"\\") == null) tok.value else std.Io.Dir.path.basename(tok.value);
            if (!packed_words.contains(&wrappers, base)) break;
            const is_env = std.mem.eql(u8, base, "env");
            while (nextWord(toks, &i)) |a| {
                const v = a.value;
                if (std.mem.eql(u8, v, "--")) break;
                if (std.mem.eql(u8, base, "command") and (std.mem.eql(u8, v, "-v") or std.mem.eql(u8, v, "-V"))) return;
                if (is_env and (std.mem.eql(u8, v, "-") or std.mem.eql(u8, v, "--ignore-environment") or std.mem.eql(u8, v, "--unset=HOME") or (v.len >= 2 and v[0] == '-' and v[1] != '-' and std.mem.findScalar(u8, v[1 .. 1 + (std.mem.findAny(u8, v[1..], "SCu") orelse v.len - 1)], 'i') != null))) self.s.ht = true;
                if (is_env and v.len >= 2 and v[0] == '-' and v[1] != '-') {
                    for (v[1..], 1..) |ch, k| if (ch == 'S' or ch == 'C' or ch == 'u') {
                        const val = if (k + 1 < v.len) a else nextWord(toks, &i) orelse break;
                        const s = if (k + 1 < v.len) v[k + 1 ..] else val.value;
                        if (ch == 'S') return self.scanEnvSplit(s, toks[i..], cmd_cwd, cmd_unc, gd, gd_dyn, depth + 1);
                        if (ch == 'u' and std.mem.eql(u8, s, "HOME")) self.s.ht = true else if (ch == 'C' and hasDyn(val.raw)) cmd_unc = true else if (ch == 'C') self.s.cwds = try self.stepDirs(self.s.cwds, val.raw, s, &.{}, 0);
                        break;
                    };
                } else if (is_env and (std.mem.eql(u8, v, "--split-string") or std.mem.startsWith(u8, v, "--split-string="))) {
                    const s = if (v.len > 14) v[15..] else (nextWord(toks, &i) orelse break).value;
                    return self.scanEnvSplit(s, toks[i..], cmd_cwd, cmd_unc, gd, gd_dyn, depth + 1);
                } else if (is_env and (std.mem.eql(u8, v, "--chdir") or std.mem.startsWith(u8, v, "--chdir="))) {
                    const val = if (v.len > 7) a else nextWord(toks, &i) orelse break;
                    if (hasDyn(val.raw)) cmd_unc = true else self.s.cwds = try self.stepDirs(self.s.cwds, val.raw, if (v.len > 7) v[8..] else val.value, &.{}, if (v.len > 7) 3 else 0);
                } else if (wrapperTakesVal(base, v)) {
                    const val = nextWord(toks, &i) orelse break;
                    if (is_env and std.mem.eql(u8, v, "--unset") and std.mem.eql(u8, val.value, "HOME")) self.s.ht = true else if (std.mem.eql(u8, base, "sudo") and std.mem.eql(u8, v, "-D") and hasDyn(val.raw)) cmd_unc = true else if (std.mem.eql(u8, base, "sudo") and std.mem.eql(u8, v, "-D")) self.s.cwds = try self.stepDirs(self.s.cwds, val.raw, val.value, &.{}, 0);
                } else if (v.len == 0 or v[0] != '-') {
                    i -= 1;
                    break;
                }
            }
            if (std.mem.eql(u8, base, "timeout")) _ = nextWord(toks, &i);
            in_env = is_env;
            base = "";
        }
        for (if (base.len > 0) toks[i - 1 ..] else @as([]const command_lex.ArgvToken, &.{}), 0..) |a, j| outer_ht = outer_ht or (std.mem.startsWith(u8, a.value, "HOME") and (a.value.len == 4 or std.mem.findScalar(u8, "=+?[", a.value[4]) != null)) or ((std.mem.eql(u8, base, "printf") or std.mem.eql(u8, base, "print")) and ((std.mem.startsWith(u8, a.value, "-") and (std.mem.find(u8, a.value, "vHOME") != null or (hasDyn(a.raw) and std.mem.findScalar(u8, a.value, 'v') != null))) or (j > 0 and hasDyn(a.raw) and std.mem.startsWith(u8, toks[i - 1 + j - 1].value, "-") and std.mem.endsWith(u8, toks[i - 1 + j - 1].value, "v")))) or ((std.mem.eql(u8, base, "declare") or std.mem.eql(u8, base, "typeset") or std.mem.eql(u8, base, "local")) and (std.mem.find(u8, a.value, "=HOME") != null or (std.mem.startsWith(u8, a.value, "-") and std.mem.findScalar(u8, a.value, 'n') != null))) or (packed_words.contains(&packed_words.pack(.{ "export", "unset", "readonly", "read", "declare", "typeset", "local", "mapfile", "readarray", "getopts", "select" }), base) and hasDyn(a.raw[0 .. std.mem.findScalar(u8, a.raw, '=') orelse a.raw.len]));
        if (std.mem.eql(u8, base, "cd") or std.mem.eql(u8, base, "pushd")) {
            var target: ?command_lex.ArgvToken = null;
            while (nextWord(toks, &i)) |a| if (std.mem.eql(u8, a.value, "--") or (!std.mem.eql(u8, a.value, "-L") and !std.mem.eql(u8, a.value, "-P") and !std.mem.eql(u8, a.value, "-n"))) {
                target = if (std.mem.eql(u8, a.value, "--")) nextWord(toks, &i) else a;
                break;
            };
            if (target == null or hasDyn(target.?.raw) or target.?.value.len == 0 or std.mem.eql(u8, target.?.value, "-")) cd_dyn.* = true else self.s.cwds, cd_dir.* = .{ try self.stepDirs(self.s.cwds, target.?.raw, target.?.value, if (self.t.keep or self.s.unc) self.s.cwds else &.{}, 0), "" };
        } else if (packed_words.contains(&shell_bins, base)) {
            var saw_c = false;
            var script: ?[]const u8 = null;
            while (nextWord(toks, &i)) |a| {
                if (std.mem.eql(u8, a.value, "--") or a.value.len < 2 or (a.value[0] != '-' and a.value[0] != '+')) {
                    script = if (!std.mem.eql(u8, a.value, "--")) a.value else if (nextWord(toks, &i)) |sc| sc.value else null;
                    break;
                }
                const is_short = a.value[1] != '-' and a.value[1] != '+';
                if (is_short and a.value[0] == '-' and std.mem.findScalar(u8, a.value[1..], 'c') != null) saw_c = true;
                if (is_short and std.mem.findAny(u8, a.value[1..], "oO") != null) _ = nextWord(toks, &i);
            }
            if (saw_c and script != null) try self.scan(script.?, cmd_cwd, cmd_unc, depth + 1);
        } else if (std.mem.eql(u8, base, "eval")) {
            var buf: std.ArrayList(u8) = .empty;
            while (nextWord(toks, &i)) |a| {
                if (hasDyn(a.raw)) self.s.ht = true;
                if (buf.items.len == 0 and std.mem.eql(u8, a.value, "--")) continue;
                if (buf.items.len > 0) try buf.append(self.arena, ' ');
                try buf.appendSlice(self.arena, a.value);
            }
            if (buf.items.len > 0) try self.scan(buf.items, cmd_cwd, cmd_unc, depth + 1);
            if (buf.items.len > 0 and (self.t.last_ht or depth >= max_git_scan_depth)) self.s.ht = true;
        } else if (std.mem.eql(u8, base, "git")) {
            while (nextWord(toks, &i)) |a| {
                const v = a.value;
                if (std.mem.eql(u8, v, "--") or v.len == 0 or v[0] != '-') break;
                if (std.mem.startsWith(u8, v, "-C")) {
                    const val = if (v.len > 2) a else nextWord(toks, &i) orelse break;
                    const p = if (v.len > 2) v[2..] else val.value;
                    if (hasDyn(val.raw) or p.len == 0) cmd_unc = true else self.s.cwds = try self.stepDirs(self.s.cwds, val.raw, p, &.{}, 0);
                } else if (std.mem.eql(u8, v, "--git-dir") or std.mem.startsWith(u8, v, "--git-dir=")) {
                    const val = if (v.len > 9) a else nextWord(toks, &i) orelse break;
                    const p = if (v.len > 9) v[10..] else val.value;
                    gd_dyn = hasDyn(val.raw) or p.len == 0;
                    if (!gd_dyn) gd = p;
                    if (!gd_dyn) self.t.gd = .{ .raw = val.raw, .flags = if (v.len > 9) 3 else 0 };
                } else if (packed_words.contains(&git_val_opts, v)) _ = nextWord(toks, &i);
            }
            if (cmd_unc or gd_dyn) {
                self.add(self.resolved_cwd);
                self.incomplete = true;
            }
            for (if (!gd_dyn and gd != null) try self.stepDirs(self.s.cwds, self.t.gd.raw, gd.?, &.{}, self.t.gd.flags) else self.s.cwds) |res| self.add(if (!gd_dyn and gd != null and std.Io.Dir.path.isAbsolute(res) and std.mem.eql(u8, std.Io.Dir.path.basename(res), ".git")) std.Io.Dir.path.dirname(res) orelse "/" else res);
        }
    }

    noinline fn scanEnvSplit(self: *GitTargetCollector, s: []const u8, rest: []const command_lex.ArgvToken, cwd: []const u8, unc: bool, gd: ?[]const u8, gd_dyn: bool, depth: usize) std.mem.Allocator.Error!void {
        if (depth > max_git_scan_depth) {
            self.incomplete = true;
            return;
        }
        if (gd_dyn) self.incomplete = true;
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.appendSlice(self.arena, &.{ "env ", s });
        for (rest) |t| try parts.appendSlice(self.arena, &.{ " ", t.raw });
        const tail = try std.mem.concat(self.arena, u8, parts.items);
        for (if (!gd_dyn and gd != null) try self.stepDirs(self.s.cwds, self.t.gd.raw, gd.?, &.{}, @as(u4, self.t.gd.flags) | (@as(u4, @intFromBool(depth >= max_git_scan_depth)) << 2)) else @as([]const []const u8, &.{""}), 0..) |gr, k| if (gr.len > 0 and !std.Io.Dir.path.isAbsolute(gr)) self.add(gr) else try self.scan(if (gr.len > 0) try std.mem.concat(self.arena, u8, &.{ "GIT_DIR=", try command_lex.quoteWord(self.arena, gr), " ", tail }) else tail, cwd, unc or gd_dyn, depth + @intFromBool(k > 0));
    }
};

noinline fn pushDir(buf: *[max_git_target_dirs][]const u8, len: *usize, dir: []const u8, ov: *bool, inc: *bool, mark: bool) void {
    if (mark) inc.* = true;
    for (buf[0..len.*]) |seen| if (std.mem.eql(u8, seen, dir)) return;
    if (len.* < max_git_target_dirs) buf[len.*], len.* = .{ dir, len.* + 1 } else ov.*, inc.* = .{ true, true };
}

fn wrapperTakesVal(base: []const u8, v: []const u8) bool {
    return if (std.mem.eql(u8, base, "env")) std.mem.eql(u8, v, "--unset") else if (std.mem.eql(u8, base, "sudo")) packed_words.contains(&sudo_val_opts, v) else if (std.mem.eql(u8, base, "xargs")) packed_words.contains(&xargs_val_opts, v) else if (std.mem.eql(u8, base, "exec")) std.mem.eql(u8, v, "-a") else if (std.mem.eql(u8, base, "nice")) std.mem.eql(u8, v, "-n") else if (std.mem.eql(u8, base, "time")) std.mem.eql(u8, v, "-o") or std.mem.eql(u8, v, "-f") else if (std.mem.eql(u8, base, "doas")) std.mem.eql(u8, v, "-u") or std.mem.eql(u8, v, "-C") else if (std.mem.eql(u8, base, "stdbuf")) std.mem.eql(u8, v, "-i") or std.mem.eql(u8, v, "-o") or std.mem.eql(u8, v, "-e") else std.mem.eql(u8, base, "timeout") and (std.mem.eql(u8, v, "-k") or std.mem.eql(u8, v, "--kill-after") or std.mem.eql(u8, v, "-s") or std.mem.eql(u8, v, "--signal"));
}

fn nextWord(toks: []const command_lex.ArgvToken, i: *usize) ?command_lex.ArgvToken {
    while (i.* < toks.len) {
        const t = toks[i.*];
        i.* += 1;
        if (!t.quoted and command_lex.redirection_kind(t.value)) i.* = @min(i.* + 1, toks.len) else if (!(!t.quoted and boundedDecimal(t.raw, 99) and i.* < toks.len and t.end == toks[i.*].start and !toks[i.*].quoted and command_lex.redirection_kind(toks[i.*].value))) return t;
    }
    return null;
}

fn isEnvAssign(raw: []const u8) bool {
    const eq = std.mem.findScalar(u8, raw, '=') orelse return false;
    if (eq == 0 or (!std.ascii.isAlphabetic(raw[0]) and raw[0] != '_')) return false;
    if (command_lex.is_safe_env_assignment(raw[0 .. eq + 1])) return true;
    for (raw[1..eq]) |b| if (!std.ascii.isAlphanumeric(b) and b != '_') return false;
    return true;
}

fn hasNewlineBetween(s: []const u8, start: usize, end: usize) bool {
    var i = start;
    while (i < end) : (i += 1) {
        i = command_lex.skipLineContinuations(s[0..end], i);
        if (i < end and s[i] == '\n') return true;
    }
    return false;
}

fn hasDyn(raw: []const u8) bool {
    var sq = false;
    var dq = false;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and !sq) i += 1 else if (raw[i] == '\'' and !dq) sq = !sq else if (raw[i] == '"' and !sq) dq = !dq else if (!sq and (raw[i] == '$' or raw[i] == '`')) return true;
    }
    return false;
}

fn isCommentStart(s: []const u8, i: usize) bool {
    const b = command_lex.endBeforeContinuations(s, i);
    return b == 0 or command_lex.delimitsWordAt(s, b - 1);
}

const MaskedCommand = struct {
    text: []const u8,
    incomplete: bool = false,
};

fn validUtf8NoNulPrefixLen(s: []const u8) usize {
    const no_nul = std.mem.findScalar(u8, s, 0) orelse s.len;
    if (std.unicode.utf8ValidateSlice(s[0..no_nul])) return no_nul;
    var i: usize = 0;
    while (i < no_nul) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch return i;
        if (i + seq_len > no_nul or !std.unicode.utf8ValidateSlice(s[i .. i + seq_len])) return i;
        i += seq_len;
    }
    return no_nul;
}

fn maskSubSpans(arena: std.mem.Allocator, s: []const u8, buf: *[32]SubSpan, len: *usize) std.mem.Allocator.Error!MaskedCommand {
    var masked: ?[]u8 = null;
    var sq = false;
    var dq = false;
    var quote_start: usize = 0;
    var incomplete = false;
    var stop = s.len;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (sq) {
            if (c == '\'') sq = false;
        } else if (c == '\\') {
            if (i + 1 >= s.len) {
                incomplete = true;
                stop = if (dq) quote_start else i;
                break;
            }
            i += 1;
        } else if (c == '\'' and !dq) {
            sq = true;
            quote_start = i;
        } else if (c == '"') {
            if (!dq) quote_start = i;
            dq = !dq;
        } else if (!dq and c == '#' and isCommentStart(s, i)) {
            const start = i;
            while (i + 1 < s.len and s[i + 1] != '\n') i += 1;
            if (masked == null) masked = try arena.dupe(u8, s);
            @memset(masked.?[start .. i + 1], ' ');
        } else if (c == '`' or ((c == '$' or (!dq and (c == '<' or c == '>'))) and command_lex.byteAfterContinuations(s, i + 1) == '(')) {
            const bt = c == '`';
            const open = if (bt) i + 1 else command_lex.skipLineContinuations(s, i + 1) + 1;
            const close = findSubEnd(s, open, bt, 0) orelse {
                incomplete = true;
                if (len.* < buf.len) {
                    buf[len.*] = .{ .start = i, .body = s[open..], .bt = bt, .dq = dq };
                    len.* += 1;
                }
                stop = if (dq) quote_start else i;
                break;
            };
            if (len.* >= buf.len) {
                incomplete = true;
                stop = if (dq) quote_start else i;
                break;
            }
            buf[len.*] = .{ .start = i, .body = s[open..close], .bt = bt, .dq = dq };
            len.* += 1;
            if (masked == null) masked = try arena.dupe(u8, s);
            @memset(masked.?[i .. close + 1], ' ');
            masked.?[i] = '$';
            i = close;
        }
    }
    if (stop == s.len and (sq or dq)) {
        incomplete = true;
        stop = quote_start;
    }
    return .{ .text = (masked orelse s)[0..stop], .incomplete = incomplete };
}

fn findSubEnd(s: []const u8, start: usize, bt: bool, nest: usize) ?usize {
    if (nest > max_git_scan_depth * 2) return null;
    var depth: usize = 1;
    var sq = false;
    var dq = false;
    var i = start;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (bt) {
            if (c == '\\') i += 1 else if (c == '`') return i;
        } else if (sq) sq = c != '\'' else if (c == '\\') i += 1 else if (c == '\'' and !dq) sq = true else if (c == '"') dq = !dq else if (!dq and c == '#' and isCommentStart(s, i)) {
            while (i + 1 < s.len and s[i + 1] != '\n') i += 1;
        } else if (!dq and c == '(') depth += 1 else if (!dq and c == ')') {
            depth -= 1;
            if (depth == 0) return i;
        } else if (c == '`') i = findSubEnd(s, i + 1, true, nest + 1) orelse return null else if (dq and c == '$' and command_lex.byteAfterContinuations(s, i + 1) == '(') i = findSubEnd(s, command_lex.skipLineContinuations(s, i + 1) + 1, false, nest + 1) orelse return null;
        if (i >= s.len) return null;
    }
    return null;
}

fn unescapeBacktick(arena: std.mem.Allocator, body: []const u8, dq: bool) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\' and i + 1 < body.len and (body[i + 1] == '\n' or body[i + 1] == '$' or body[i + 1] == '`' or body[i + 1] == '\\' or (dq and body[i + 1] == '"'))) {
            if (body[i + 1] != '\n') try out.append(arena, body[i + 1]);
            i += 1;
        } else try out.append(arena, body[i]);
    }
    return out.items;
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

    return ownPlan(alloc, command, resolved_cwd, planned.items);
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
    try argv.appendSlice(alloc, &.{ "--color=never", "--max-count=100" });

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

test "git config null byte helper keeps unavailable refusal unsafe_git and detects git targets" {
    const unavail: GitSource = .{ .fixed = .{ .refused = .repo_config_unavailable } };
    for ([_][]const u8{ "git status", "git diff --stat", "git log --oneline -n 5", "git status --short | wc -l" }) |command| {
        try expectApprovalWithGit(command, false, .linux, .unsafe_git, unavail);
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "git", "git status", "  \tgit\tdiff", "git|cat", "git;echo" }) |command| {
        const scan = try collectGitTargetDirs(arena, command, "/workspace");
        try std.testing.expect(!scan.incomplete);
        try std.testing.expectEqual(@as(usize, 1), scan.dirs.len);
        try std.testing.expectEqualStrings("/workspace", scan.dirs[0]);
    }
    for ([_][]const u8{ "", "git-lfs", "github", "echo git", "git/foo" }) |command| {
        const scan = try collectGitTargetDirs(arena, command, "/workspace");
        try std.testing.expect(!scan.incomplete);
        try std.testing.expectEqual(@as(usize, 0), scan.dirs.len);
    }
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
}

fn expectScan(command: []const u8, expected: []const []const u8, expected_incomplete: bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try collectGitTargetDirs(arena_state.allocator(), command, "/ws");
    try std.testing.expectEqual(expected_incomplete, got.incomplete);
    try std.testing.expectEqual(expected.len, got.dirs.len);
    for (expected, got.dirs) |exp, act| try std.testing.expectEqualStrings(exp, act);
}

fn expectTargets(command: []const u8, expected: []const []const u8) !void {
    return expectScan(command, expected, false);
}

fn checkCollectGitTargetDirsOom(alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const got = try collectGitTargetDirs(
        arena_state.allocator(),
        "cd /a && env -C /b GIT_DIR=/c/.git git status; echo \"$(git -C /d log)\" && `git status` && cat <(git -C /e diff)",
        "/ws",
    );
    try std.testing.expect(got.dirs.len >= 3);
}

test "harden auto git routing: collectGitTargetDirs covers wrappers, dirs, substitutions, newlines, bounds, and ignores plain text" {
    // Plain text arguments mentioning git must return empty.
    for ([_][]const u8{
        "",
        "   \t\n  ",
        "echo git",
        "echo \"git status\"",
        "printf 'fix: mention git\\n'",
        "printf 'git commit -m \"git\"\\n'",
        "gh pr create --title \"git\"",
        "echo \"commit: update git config\"",
        "echo '$(git status)'",
        "echo '\\$(git status)'",
        "echo hi \\\ngit status",
        "# git status\necho ok",
        "command -v git",
        "which git",
        "eval 'echo git'",
        "env -S 'echo git'",
        "'FOO=1' git status",
    }) |command| {
        try expectTargets(command, &.{});
    }

    // Direct, quoted, path-qualified, newlines, and wrappers.
    for ([_][]const u8{
        "git status",
        "\"/usr/bin/git\" status",
        "/usr/bin/git status",
        "'git' status",
        "\\git status",
        "echo hi\ngit status",
        "env -i git status",
        "command -p git status",
        "exec -a g git status",
        "nohup git status &",
        "time -p git status",
        "nice -n 5 git status",
        "stdbuf -oL git status",
        "timeout 5 git status",
        "timeout -k 1 -s TERM 5 git status",
        "sudo -n -u root git status",
        "doas -u root git status",
        "xargs -I{} git status",
        "! git status",
        "echo \"$(git status)\"",
        "echo `git status`",
        "cat <(git status)",
        "tee >(git status)",
        "sh -c 'git status'",
        "bash -lc 'git status'",
        "bash --norc -c 'git status'",
        "bash --noprofile -c 'git status'",
        "bash --login -c 'git status'",
        "bash --posix -c 'git status'",
        "zsh --no-rcs -c 'git status'",
        "bash -o pipefail -c 'git status'",
        "bash -O extglob -c 'git status'",
        "bash +O extglob -c 'git status'",
        "zsh -euo pipefail -c 'git status'",
        "dash -c 'git status'",
        "env 'FOO=1' git status",
        "env -S 'FOO=1' git status",
        "env --split-string='FOO=1' git status",
        "env -S'git status'",
        "env -iS 'git status'",
        "timeout -- 5 git status",
        "eval 'git status'",
        "eval git status",
        "noglob git status",
        "nocorrect git status",
        "coproc git status",
        "2>/dev/null git status",
        "git commit -m \"git\"",
    }) |command| {
        try expectTargets(command, &.{"/ws"});
    }

    // Directory tracking: -C, cd, pushd, GIT_DIR=, --git-dir, env -C, subshell.
    try expectTargets("git -C /p status", &.{"/p"});
    try expectTargets("git -C sub status", &.{"/ws/sub"});
    try expectTargets("git -C /a -C b status", &.{"/a/b"});
    try expectTargets("git -c core.pager=cat -C /p status", &.{"/p"});
    try expectTargets("cd /p && git status", &.{"/p"});
    try expectTargets("pushd /p && git status", &.{"/p"});
    try expectScan("cd /p; git status", &.{ "/ws", "/p" }, true);
    try expectTargets("(cd /p) && git status", &.{"/ws"});
    try expectTargets("(cd /p && git status)", &.{"/p"});
    try expectTargets("cd /p && echo \"$(git status)\"", &.{"/p"});
    try expectTargets("GIT_DIR=/p/.git git status", &.{"/p"});
    try expectTargets("git --git-dir=/p/.git status", &.{"/p"});
    try expectTargets("git --git-dir /p/.git status", &.{"/p"});
    try expectTargets("env -C /p git status", &.{"/p"});
    try expectTargets("env -iC /p git status", &.{"/p"});
    try expectTargets("env -iC/p git status", &.{"/p"});
    try expectTargets("env 'GIT_DIR=/p/.git' git status", &.{"/p"});
    try expectTargets("env -- 'GIT_DIR=/p/.git' git status", &.{"/p"});
    try expectTargets("env -S 'GIT_DIR=/p/.git' git status", &.{"/p"});
    try expectTargets("env -S '-C /p' git status", &.{"/p"});
    try expectTargets("GIT_DIR=/p/.git env -S 'FOO=1' git status", &.{"/p"});
    try expectTargets("env --chdir=/p git status", &.{"/p"});
    try expectTargets("env -S 'git -C /p status'", &.{"/p"});
    try expectTargets("eval -- 'git -C /p status'", &.{"/p"});
    try expectTargets("eval git -C /p status", &.{"/p"});
    try expectTargets("sh -c 'cd /p && git status'", &.{"/p"});

    // Incomplete scans keep discovered folders, mark incomplete, and never invent resolved_cwd for non-git commands.
    try expectScan("echo 'unterminated", &.{}, true);
    try expectScan("echo \"unterminated", &.{}, true);
    try expectScan("echo \"$(unterminated", &.{}, true);
    try expectScan("echo $(git status", &.{"/ws"}, true);
    try expectScan("git -C /blocked && echo \"$(unterminated", &.{"/blocked"}, true);
    try expectScan("git -C /blocked && echo 'unterminated", &.{"/blocked"}, true);
    try expectScan("git -C /blocked && echo \\", &.{"/blocked"}, true);
    try expectScan("git -C /blocked commit -m \"unterminated", &.{"/blocked"}, true);
    try expectScan("GIT_DIR=/blocked/.git git commit -m \"unterminated", &.{"/blocked"}, true);
    try expectScan("git -C /blocked && echo \"$(git -C /evil status", &.{ "/blocked", "/evil" }, true);
    try expectScan("git -C /blocked status && env -S 'git -C /evil status && echo \"unterminated'", &.{ "/blocked", "/evil" }, true);
    try expectScan("git -C /blocked status && eval 'git -C /evil status && echo \"unterminated'", &.{ "/blocked", "/evil" }, true);
    try expectScan("env -S 'echo \"unterminated'", &.{}, true);
    try expectScan("GIT_DIR=\"$D\" env -S 'echo hi'", &.{}, true);
    try expectScan("git -C /blocked\x00echo hi", &.{"/blocked"}, true);
    try expectScan("git -C /blocked && echo \xff", &.{"/blocked"}, true);
    try expectScan("git -C /blocked && echo hi # it's", &.{"/blocked"}, false);
    try expectScan("$(echo git) status", &.{"/ws"}, true);
    try expectScan("git -C \"$D\" status", &.{"/ws"}, true);
    try expectScan("$(echo $(echo $(echo $(echo $(echo hi)))))", &.{"/ws"}, true);
    try expectScan("echo $(echo $(echo $(echo $(echo $(echo hi)))))", &.{}, true);
    try expectScan(
        "sh -c \"sh -c 'sh -c \\\"sh -c hi\\\"'\"",
        &.{},
        false,
    );
    try expectScan(
        "git -C /blocked status && sh -c \"sh -c 'sh -c \\\"sh -c \\\\\\\"sh -c hi\\\\\\\"\\\"'\"",
        &.{"/blocked"},
        true,
    );

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 20 distinct -C targets keep the first 16 in order and mark incomplete.
    var many: std.Io.Writer.Allocating = .init(arena);
    for (0..20) |idx| try many.writer.print("git -C /r{d} status; ", .{idx});
    const capped = try collectGitTargetDirs(arena, many.written(), "/ws");
    try std.testing.expect(capped.incomplete);
    try std.testing.expectEqual(@as(usize, max_git_target_dirs), capped.dirs.len);
    for (0..max_git_target_dirs) |idx| {
        const expected_dir = try arena.print("/r{d}", .{idx});
        try std.testing.expectEqualStrings(expected_dir, capped.dirs[idx]);
    }

    // Commands longer than max_command_bytes scan their prefix, keep discovered folders, and mark incomplete.
    const pad: [10_000]u8 = @splat('a');
    const long_blocked = try std.mem.concat(arena, u8, &.{ "git -C /blocked && echo ", &pad });
    const long_blocked_scan = try collectGitTargetDirs(arena, long_blocked, "/ws");
    try std.testing.expect(long_blocked_scan.incomplete);
    try std.testing.expectEqual(@as(usize, 1), long_blocked_scan.dirs.len);
    try std.testing.expectEqualStrings("/blocked", long_blocked_scan.dirs[0]);

    const long_quoted_blocked = try std.mem.concat(arena, u8, &.{ "git -C /blocked && echo \"", &pad, "\"" });
    const long_quoted_scan = try collectGitTargetDirs(arena, long_quoted_blocked, "/ws");
    try std.testing.expect(long_quoted_scan.incomplete);
    try std.testing.expectEqual(@as(usize, 1), long_quoted_scan.dirs.len);
    try std.testing.expectEqualStrings("/blocked", long_quoted_scan.dirs[0]);

    const long_plain = try std.mem.concat(arena, u8, &.{ "echo ", &pad });
    const long_plain_scan = try collectGitTargetDirs(arena, long_plain, "/ws");
    try std.testing.expect(long_plain_scan.incomplete);
    try std.testing.expectEqual(@as(usize, 0), long_plain_scan.dirs.len);

    // Multi-byte UTF-8 split across max_command_bytes still keeps earlier discovered folder.
    const utf8_pad: [max_command_bytes - 25]u8 = @splat('a');
    const long_utf8 = try std.mem.concat(arena, u8, &.{ "git -C /blocked && echo ", &utf8_pad, "\xf0\x9f\x98\x80" });
    const long_utf8_scan = try collectGitTargetDirs(arena, long_utf8, "/ws");
    try std.testing.expect(long_utf8_scan.incomplete);
    try std.testing.expectEqual(@as(usize, 1), long_utf8_scan.dirs.len);
    try std.testing.expectEqualStrings("/blocked", long_utf8_scan.dirs[0]);

    try std.testing.checkAllAllocationFailures(@import("../shared/testing_allocator.zig").no_resize, checkCollectGitTargetDirsOom, .{});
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

const collect_git_target_dirs_buffer_bytes: usize = 1024;

fn fuzzCollectGitTargetDirs(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffer: [collect_git_target_dirs_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    const scan = try collectGitTargetDirs(arena_state.allocator(), bytes, "/workspace");
    try std.testing.expect(scan.dirs.len <= max_git_target_dirs);
    for (scan.dirs) |dir| try std.testing.expect(dir.len > 0);
}

test "collectGitTargetDirs stays bounded and fails closed on fuzzed commands" {
    try std.testing.fuzz({}, fuzzCollectGitTargetDirs, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "echo git",
            "git status -sb",
            "cd /p && git -C sub status",
            "env -C /p GIT_DIR=.git /usr/bin/git status",
            "echo \"$(git status)\" `git log` <(git diff)",
            "sh -c 'git status'",
            "echo 'unterminated",
            "echo \"unterminated",
            "git -C /blocked && $(unterminated",
            "git -C /blocked && echo hi # it's",
            "git -C /blocked && echo \\",
            "git -C /blocked\x00echo",
        }) ++ @import("fuzz_corpus").collect_git_target_dirs.*),
    });
}

test "every saved input of the collect_git_target_dirs fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").collect_git_target_dirs, collect_git_target_dirs_buffer_bytes);
}

test "isGitRepoSafe checks nearest existing ancestor and rejects dangling links and non-dirs" {
    const os = @import("builtin").target.os.tag;
    if (comptime os != .macos and os != .linux) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "clean");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.inc", .data = "[core]\n\tfsmonitor = /bin/true\n" });
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "outside.inc" }), "blocked/.git/linked.inc", .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/config", .data = "[include]\n\tpath = linked.inc\n" });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "missing-target" }), "dangling", .{});
    (try tmp.dir.createFile(std.testing.io, "file", .{})).close(std.testing.io);

    try std.testing.expect(try isGitRepoSafe(arena, try std.Io.Dir.path.join(arena, &.{ root, "clean/sub/missing" })));
    try std.testing.expect(!try isGitRepoSafe(arena, try std.Io.Dir.path.join(arena, &.{ root, "blocked/sub/missing" })));
    try std.testing.expect(!try isGitRepoSafe(arena, try std.Io.Dir.path.join(arena, &.{ root, "dangling" })));
    try std.testing.expect(!try isGitRepoSafe(arena, try std.Io.Dir.path.join(arena, &.{ root, "dangling/sub" })));
    try std.testing.expect(!try isGitRepoSafe(arena, try std.Io.Dir.path.join(arena, &.{ root, "file/sub" })));

    defer setGitPreparedForTest(null);
    setGitPreparedForTest(.{ .refused = .repo_config_unavailable });
    try std.testing.expect(!try isGitRepoSafe(arena, "/ws"));
    setGitPreparedForTest(.{ .refused = .git_missing });
    try std.testing.expect(try isGitRepoSafe(arena, "/ws"));
}

test "collectGitTargetDirs preserves fallback directories across uncertain cd transitions" {
    const hasDir = struct {
        fn check(command: []const u8, needle: []const u8, want: bool) !void {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const scan = try collectGitTargetDirs(arena_state.allocator(), command, "/ws");
            var found = false;
            for (scan.dirs) |d| if (std.mem.eql(u8, d, needle)) {
                found = true;
            };
            try std.testing.expectEqual(want, found);
        }
    }.check;

    try hasDir("cd /p && cd /missing; git status", "/p", true);
    try hasDir("cd /p || cd /c && git status", "/p", true);
    try hasDir("cd /p && cd /missing || git status", "/p", true);
    try hasDir("cd /p\ncd /missing\ngit status", "/p", true);
    try hasDir("cd /p && cd /missing; echo $(git status)", "/p", true);
    try hasDir("(cd /p; true); git status", "/p", false);
    try hasDir("cd /p && (cd /missing; git status)", "/p", true);
    try hasDir("cd /a && cd /x/y; git -C ../p status", "/p", true);
    try hasDir("cd /ws/a && cd /ws/x/y; git -C ../p status", "/ws/p", true);
    try expectTargets("cd /p && cd /c && git status", &.{"/c"});
    try expectTargets("(cd /p; true); git status", &.{"/ws"});
    try expectScan("cd /p; git status", &.{ "/ws", "/p" }, true);
}

test "collectGitTargetDirs expands unquoted tilde targets and fails closed on unknown tilde users" {
    if (comptime @import("builtin").target.os.tag == .wasi or @import("builtin").target.os.tag == .freestanding) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // Unset and relative HOME fail closed for unquoted `~` / `~/`.
    const unset_scan = try collectGitTargetDirs(arena, "git -C ~/work status", "/ws");
    try std.testing.expect(unset_scan.incomplete);
    var saw_unset = false;
    for (unset_scan.dirs) |d| if (std.mem.eql(u8, d, "~/work")) {
        saw_unset = true;
    };
    try std.testing.expect(saw_unset);
    try env.put("HOME", "rel/home");
    const rel_scan = try collectGitTargetDirs(arena, "cd ~/work && git status", "/ws");
    try std.testing.expect(rel_scan.incomplete);
    try std.testing.expectEqualStrings("~/work", rel_scan.dirs[0]);

    const home = "/Users/example/home";
    try env.put("HOME", home);
    const work = try std.Io.Dir.path.resolveAlloc(arena, &.{ home, "work" });
    const app = try std.Io.Dir.path.resolveAlloc(arena, &.{ work, "app" });
    const blocked = try std.Io.Dir.path.resolveAlloc(arena, &.{ home, "blocked" });

    try expectTargets("git -C ~ status", &.{home});
    try expectTargets("git -C ~/work/app status", &.{app});
    try expectTargets("git -C ~/'work' status", &.{work});
    try expectTargets("git --git-dir ~/work/app/.git log", &.{app});
    try expectTargets("git --git-dir=~/work/app/.git log", &.{ app, "/ws/~/work/app" });
    try expectTargets("GIT_DIR=~/work/app/.git git status", &.{app});
    try expectTargets("cd ~/work && cd app && git status", &.{app});
    try expectTargets("cd ~/work && git -C app status", &.{app});
    try expectTargets("env -C ~/work git status", &.{work});
    try expectTargets("env --chdir=~/work git status", &.{ work, "/ws/~/work" });
    try expectTargets("sudo -D ~/work git status", &.{work});
    try expectTargets("git -C '~/work' status", &.{"/ws/~/work"});
    try expectTargets("git -C~/work status", &.{"/ws/~/work"});
    try expectTargets("git --git-dir='~/work/.git' status", &.{"/ws/~/work"});
    try expectTargets("env 'GIT_DIR=~/work/.git' git status", &.{"/ws/~/work"});

    const or_scan = try collectGitTargetDirs(arena, "cd ~/blocked || cd ~/work/app && git status", "/ws");
    var saw_blocked = false;
    var saw_app = false;
    for (or_scan.dirs) |d| {
        if (std.mem.eql(u8, d, blocked)) saw_blocked = true;
        if (std.mem.eql(u8, d, app)) saw_app = true;
    }
    try std.testing.expect(saw_blocked and saw_app);

    const c_user = try collectGitTargetDirs(arena, "git -C ~nonexistent/repo status", "/ws");
    try std.testing.expect(c_user.incomplete);
    var saw_c_user = false;
    for (c_user.dirs) |d| if (std.mem.eql(u8, d, "~nonexistent/repo")) {
        saw_c_user = true;
    };
    try std.testing.expect(saw_c_user);

    const cd_user = try collectGitTargetDirs(arena, "cd ~nonexistent && git status", "/ws");
    try std.testing.expect(cd_user.incomplete);
    try std.testing.expectEqual(@as(usize, 1), cd_user.dirs.len);
    try std.testing.expectEqualStrings("~nonexistent", cd_user.dirs[0]);

    const cd_user_sub = try collectGitTargetDirs(arena, "cd ~nonexistent && cd sub && git status", "/ws");
    try std.testing.expectEqualStrings("~nonexistent", cd_user_sub.dirs[0]);

    const cd_user_echo = try collectGitTargetDirs(arena, "cd ~nonexistent && echo hi", "/ws");
    try std.testing.expectEqual(@as(usize, 0), cd_user_echo.dirs.len);

    const gd_user = try collectGitTargetDirs(arena, "git --git-dir ~nonexistent/.git status", "/ws");
    try std.testing.expect(gd_user.incomplete);
    var saw_gd_user = false;
    for (gd_user.dirs) |d| if (std.mem.eql(u8, d, "~nonexistent/.git")) {
        saw_gd_user = true;
    };
    try std.testing.expect(saw_gd_user);
}

test "collectGitTargetDirs closes double-slash tilde, env-split, continuations, relative-after-cd, overflow, dual-literal, home taint, dotdot, and branches" {
    if (comptime @import("builtin").target.os.tag == .wasi or @import("builtin").target.os.tag == .freestanding) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("HOME", "/Users/example/home");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const has = struct {
        fn check(a: std.mem.Allocator, cmd: []const u8, needle: []const u8) !bool {
            const scan = try collectGitTargetDirs(a, cmd, "/ws");
            for (scan.dirs) |d| if (std.mem.eql(u8, d, needle)) return true;
            return false;
        }
    }.check;

    // B1: double/triple slash after ~ keeps HOME prefix.
    try expectTargets("git -C ~//blocked status", &.{"/Users/example/home/blocked"});
    try expectTargets("git -C ~///blocked status", &.{"/Users/example/home/blocked"});
    try expectTargets("git -C ~// status", &.{"/Users/example/home"});

    // B2: GIT_DIR=~ expands before env -S quoting.
    try expectTargets("GIT_DIR=~/blocked/.git env -S 'FOO=1' git status", &.{"/Users/example/home/blocked"});

    // B3: line continuations around = and ~.
    try expectTargets("GIT_DIR=\\\n~/blocked/.git git status", &.{"/Users/example/home/blocked"});
    try expectTargets("git -C \\\n~/blocked status", &.{"/Users/example/home/blocked"});
    try expectTargets("git --git-dir=\\\n~/blocked/.git status", &.{ "/Users/example/home/blocked", "/ws/~/blocked" });
    try expectTargets("git -C ~\\\n/blocked status", &.{"/Users/example/home/blocked"});

    // B4: relative GIT_DIR, --git-dir, env -C, and cd after uncertain cd.
    try std.testing.expect(try has(arena, "cd /a && cd /x/missing; git --git-dir=../blocked/.git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /a && cd /x/missing; GIT_DIR=../blocked/.git git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /a && cd /x/missing; env -C ../blocked git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /a && cd /x/missing; cd ../blocked && git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /a && cd /x/missing; env -S 'GIT_DIR=../blocked/.git' git status", "/blocked"));

    // B5: overflow fails closed only when reaching git, and never leaks out of subshells or $().
    var cds: std.Io.Writer.Allocating = .init(arena);
    for (0..18) |idx| try cds.writer.print("cd /c{d}; ", .{idx});
    const ov_git = try collectGitTargetDirs(arena, try arena.print("{s}git status", .{cds.written()}), "/ws");
    try std.testing.expect(ov_git.overflow and ov_git.incomplete);
    const ov_nongit = try collectGitTargetDirs(arena, try arena.print("{s}echo hi", .{cds.written()}), "/ws");
    try std.testing.expect(!ov_nongit.overflow and ov_nongit.dirs.len == 0);
    const ov_sub = try collectGitTargetDirs(arena, try arena.print("({s}true); git status", .{cds.written()}), "/ws");
    try std.testing.expect(!ov_sub.overflow);
    const ov_cmdsub = try collectGitTargetDirs(arena, try arena.print("echo \"$({s}echo hi)\"; git status", .{cds.written()}), "/ws");
    try std.testing.expect(!ov_cmdsub.overflow);

    // B6: dual-literal emission for env GIT_DIR=, --git-dir=, and split-quoted ~'/'.
    try expectTargets("env GIT_DIR=~/blocked/.git git status", &.{ "/Users/example/home/blocked", "/ws/~/blocked" });
    try expectTargets("git --git-dir=~/blocked/.git status", &.{ "/Users/example/home/blocked", "/ws/~/blocked" });
    try expectTargets("git -C ~'/'blocked status", &.{ "/Users/example/home/blocked", "/ws/~/blocked" });

    // B7: HOME tainting fails closed; single-command prefix on non-shell/non-builtin does not leak.
    for ([_][]const u8{
        "HOME=/blocked; git -C ~ status",
        "export HOME=/blocked; git -C ~ status",
        "unset HOME; git -C ~ status",
        "HOME=/blocked sh -c 'git -C ~ status'",
        "env HOME=/blocked sh -c 'git -C ~ status'",
        "env -u HOME sh -c 'git -C ~ status'",
        "env -uHOME sh -c 'git -C ~ status'",
        "env --unset=HOME sh -c 'git -C ~ status'",
        "env --unset HOME sh -c 'git -C ~ status'",
        "env -i sh -c 'git -C ~ status'",
        "env --ignore-environment sh -c 'git -C ~ status'",
        "HOME=/blocked && echo $(git -C ~ status)",
    }) |cmd| {
        try std.testing.expect(try has(arena, cmd, "~"));
    }
    try expectTargets("HOME=/blocked true; git -C ~/clean status", &.{"/Users/example/home/clean"});
    try expectTargets("(HOME=/blocked); git -C ~/clean status", &.{"/Users/example/home/clean"});
    // Non-absolute ~user stays retained even if followed by an absolute -C.
    try std.testing.expect(try has(arena, "git -C ~nonexistent -C /clean status", "~nonexistent"));

    // B8: physical `..` preserved alongside lexically collapsed path.
    try std.testing.expect(try has(arena, "git -C /link/../blocked status", "/link/../blocked"));
    try std.testing.expect(try has(arena, "git -C /link/../blocked status", "/blocked"));
    try std.testing.expect(try has(arena, "git -C ~/../blocked status", "/Users/example/home/../blocked"));
    try std.testing.expect(try has(arena, "git -C ~/../blocked status", "/Users/example/blocked"));

    // B9: branch operators, conditional prefixes, and >8 nested subshells.
    try std.testing.expect(try has(arena, "cd /blocked && true || cd /missing && git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /blocked && if false; then cd /missing && true; fi; git status", "/blocked"));
    try std.testing.expect(try has(arena, "cd /blocked && (((((((((cd /missing && true))))))))) && git status", "/blocked"));
    try std.testing.expect(try has(arena, "(((((((((true))))))))) && cd /blocked && (cd /missing && true) && git status", "/blocked"));
}

test "collectGitTargetDirs closes and-chain merge, case/for/select, eval home taint, alternate home mutations, and env-split depth overflow" {
    if (comptime @import("builtin").target.os.tag == .wasi or @import("builtin").target.os.tag == .freestanding) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("HOME", "/Users/example/home");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const hasFrom = struct {
        fn check(a: std.mem.Allocator, cmd: []const u8, cwd: []const u8, needle: []const u8) !bool {
            const scan = try collectGitTargetDirs(a, cmd, cwd);
            for (scan.dirs) |d| if (std.mem.eql(u8, d, needle)) return true;
            return false;
        }
    }.check;

    // N1: ending an `&&` chain after `cd /missing &&` restores prior cwds; staying inside `&&` does not.
    try std.testing.expect(try hasFrom(arena, "cd /blocked && cd /missing && true; git status", "/ws", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "cd /blocked && cd /missing && true || git status", "/ws", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "cd /blocked && cd /missing && true\ngit status", "/ws", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "cd /blocked && { cd /missing && true; }; git status", "/ws", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "cd /blocked && cd /missing && true; echo $(git status)", "/ws", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "cd /missing && true; git status", "/blocked", "/blocked"));
    try std.testing.expect(!try hasFrom(arena, "cd /blocked && cd /missing && git status", "/ws", "/blocked"));
    try std.testing.expect(!try hasFrom(arena, "(cd /blocked && cd /missing && true); git status", "/ws", "/blocked"));
    var ands: std.Io.Writer.Allocating = .init(arena);
    for (0..18) |idx| try ands.writer.print("cd /a{d} && ", .{idx});
    const and_ov = try collectGitTargetDirs(arena, try arena.print("{s}true; git status", .{ands.written()}), "/ws");
    try std.testing.expect(and_ov.overflow and and_ov.incomplete);

    // N2: case, for, select, and function definitions.
    try std.testing.expect(try hasFrom(arena, "case x in y) cd /missing && true;; esac; git status", "/blocked", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "for x in 1; do cd /missing && true; done; git status", "/blocked", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "select x in 1; do cd /missing && true; done; git status", "/blocked", "/blocked"));
    try std.testing.expect(try hasFrom(arena, "f() { cd /missing && true; }; git status", "/blocked", "/blocked"));

    // N3: eval HOME taint propagates out, including when a substitution precedes HOME= inside eval.
    for ([_][]const u8{
        "eval 'HOME=/blocked'; git -C ~ status",
        "eval 'export HOME=/blocked'; git -C ~ status",
        "eval 'HOME=/blocked' && git -C ~ status",
        "eval 'echo $(echo x); HOME=/blocked'; git -C ~ status",
    }) |cmd| {
        try std.testing.expect(try hasFrom(arena, cmd, "/ws", "~"));
    }
    try expectTargets("eval 'echo hi' && git -C ~/work/app status", &.{"/Users/example/home/work/app"});

    // N4: alternate HOME mutations and special builtins persist; prefix on non-persist cmds does not.
    for ([_][]const u8{
        "HOME+=/blocked; git -C ~ status",
        "readonly HOME=/blocked; git -C ~ status",
        "read HOME <<< /blocked; git -C ~ status",
        "echo /blocked | read HOME; git -C ~ status",
        "for HOME in /blocked; do git -C ~ status; done",
        "printf -v HOME %s /blocked; git -C ~ status",
        "builtin export HOME=/blocked; git -C ~ status",
        "sh -c 'HOME=/blocked :; git -C ~ status'",
        "sh -c 'HOME=/blocked . /dev/null; git -C ~ status'",
    }) |cmd| {
        try std.testing.expect(try hasFrom(arena, cmd, "/ws", "~"));
    }
    try std.testing.expect(try hasFrom(arena, "env - bash -c 'git -C ~/nope status'", "/ws", "~/nope"));
    try expectTargets("HOME=/other true; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("env -u HOME true; git -C ~/work/app status", &.{"/Users/example/home/work/app"});

    // N5: scanEnvSplit depth bump marks overflow when k >= 1 would exceed max_git_scan_depth.
    const deep_cmd = "sh -c \"sh -c \\\"sh -c 'GIT_DIR=/link/../blocked/.git env -S FOO=1 git status'\\\"\"";
    const deep_scan = try collectGitTargetDirs(arena, deep_cmd, "/ws");
    try std.testing.expect(deep_scan.overflow and deep_scan.incomplete);

    // P1: redirection before HOME in env -u / env --unset still taints HOME.
    try std.testing.expect(try hasFrom(arena, "env -u 2>/dev/null HOME bash -c 'git -C ~/nope status'", "/ws", "~/nope"));
    try std.testing.expect(try hasFrom(arena, "env --unset 2>/dev/null HOME bash -c 'git -C ~/nope status'", "/ws", "~/nope"));

    // P2: builtin eval and eval at max_git_scan_depth taint HOME.
    try std.testing.expect(try hasFrom(arena, "builtin eval 'echo hi; HOME=/blocked'; git -C ~ status", "/ws", "~"));
    var d4: []const u8 = "eval \"echo x; HOME=/blocked\"; git -C ~ status";
    for (0..4) |_| d4 = try arena.print("sh -c {s}", .{try command_lex.quoteWord(arena, d4)});
    try std.testing.expect(try hasFrom(arena, d4, "/ws", "~"));

    // P3: dynamic eval args taint HOME.
    try std.testing.expect(try hasFrom(arena, "eval $(echo HOME=/blocked); git -C ~ status", "/ws", "~"));
    try std.testing.expect(try hasFrom(arena, "x=HOME; eval \"$x=/blocked\"; git -C ~ status", "/ws", "~"));

    // P4k: child shell prefix HOME= does not leak out of the child shell.
    try expectTargets("HOME=/other sh -c 'echo hi'; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
}

test "collectGitTargetDirs taints indexed, wrapper-basename, attached-flag, prompt-read, and nameref HOME writes" {
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("HOME", "/Users/example/home");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    for ([_][]const u8{
        // Indexed writes and dynamic command-word early return.
        "HOME[0]=/blocked; git -C ~ status",
        "HOME[$i]=/blocked; git -C ~ status",
        "HOME[$(echo 0)]=/blocked; git -C ~ status",
        "HOME[0]=$(echo /blocked); git -C ~ status",
        "export HOME[0]=/blocked; git -C ~ status",
        "read 'HOME[0]'; git -C ~ status",
        "printf -v 'HOME[0]' %s /blocked; git -C ~ status",
        "declare -a HOME=(/blocked); git -C ~ status",
        // Wrapper-basename and git-basename assignment values.
        "HOME[0]=/blocked/env; git -C ~ status",
        "HOME[0]='/blocked/env'; git -C ~ status",
        "HOME+=/env; git -C ~ status",
        "HOME[0]+=/env; git -C ~ status",
        "HOME[1,99]=/blocked/env; git -C ~ status",
        "HOME[0]=/blocked/git; git -C ~ status",
        // Attached printf/print target flags and prompt-delimited read.
        "printf -vHOME %s /blocked; git -C ~ status",
        "print -vHOME /blocked; git -C ~ status",
        "print -rn -vHOME /blocked; git -C ~ status",
        "printf -rvHOME %s /blocked; git -C ~ status",
        "read 'HOME?p'; git -C ~ status",
        "read -r 'HOME?prompt'; git -C ~ status",
        // Nameref aliases.
        "declare -n ref=HOME; ref=/blocked; git -C ~ status",
        "typeset -n ref=HOME; ref=/blocked; git -C ~ status",
        "local -n ref=HOME; ref=/blocked; git -C ~ status",
        "declare -n ref=HOME[0]; ref=/blocked; git -C ~ status",
        "declare -n ref; ref=HOME; git -C ~ status",
        "typeset -rn ref; git -C ~ status",
        "local -n ref; git -C ~ status",
        // Dynamic command word with attached target flag or nameref flag.
        "$P -vHOME %s /blocked; git -C ~ status",
        "$(echo printf) -vHOME %s /blocked; git -C ~ status",
        "$D -n ref=HOME; git -C ~ status",
        "$D -n ref; ref=HOME; git -C ~ status",
        // Dynamic variable-name LHS and dynamic printf/print -v target.
        "export ${x}ME=/blocked; git -C ~ status",
        "export \"${x}ME=/blocked\"; git -C ~ status",
        "unset \"$v\"; git -C ~ status",
        "read -r \"$v\"; git -C ~ status",
        "printf -v $v %s /blocked; git -C ~ status",
        "printf -rv \"$v\" %s /blocked; git -C ~ status",
        "printf -v$v %s /blocked; git -C ~ status",
    }) |cmd| {
        const scan = try collectGitTargetDirs(arena, cmd, "/ws");
        var found = false;
        for (scan.dirs) |d| if (std.mem.eql(u8, d, "~")) {
            found = true;
        };
        try std.testing.expect(found);
    }

    // Paths containing '=' inside a parent directory still resolve their basename.
    try expectTargets("/tmp/a=b/git -C /blocked status", &.{"/blocked"});
    try expectTargets("./a=b/git -C /blocked status", &.{"/blocked"});
    try expectTargets("'a=b/git' -C /blocked status", &.{"/blocked"});
    try expectTargets("a\\=b/git -C /blocked status", &.{"/blocked"});
    try expectTargets("/tmp/a=b/sh -c 'git -C /blocked status'", &.{"/blocked"});
    try expectTargets("/tmp/a=b/env -C /blocked git status", &.{"/blocked"});

    // Assignment words ending in /git or /env do not trigger git target collection or wrappers.
    try expectTargets("HOME[0]=/blocked/git", &.{});
    try expectTargets("HOME[0]='/blocked/env'", &.{});
    try expectTargets("'FOO=1' git status", &.{});
    try expectTargets("env 'FOO=1' git status", &.{"/ws"});

    // Benign reads, dynamic RHS, and unrelated variables do not taint HOME.
    try expectTargets("export FOO=\"$BAR\"; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("export FOO=$(echo bar); git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("read -r var; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("printf '%s\\n' \"$HOME\"; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("printf -v foo \"$BAR\"; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("echo $HOME; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("HOMEBREW_PREFIX=1; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("HOMEDIR=1; git -C ~/work/app status", &.{"/Users/example/home/work/app"});
    try expectTargets("git log --grep=HOME && git -C ~/work/app status", &.{ "/ws", "/Users/example/home/work/app" });
}
