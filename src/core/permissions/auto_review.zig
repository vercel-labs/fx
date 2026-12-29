const std = @import("std");
const ascii_case = @import("../shared/ascii_case.zig");
const auto_classifier = @import("auto_classifier.zig");
const auto_classifier_context = @import("auto_classifier_context.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
pub const ShellClass = enum { reversible_no_exec, reversible_exec, needs_review };
const ActionInfo = struct { tool: []const u8, cmd: []const u8, cwd: []const u8, ws: []const u8, origin: []const u8 = "root", git_config_warning: ?[]const u8 = null, monitor_kind: ?[]const u8 = null, monitor_every: ?[]const u8 = null, monitor_until: ?[]const u8 = null };
const EditedFile = struct { path: []const u8, content: []const u8 };
pub const ParseOutcome = union(enum) { valid: struct { decision: auto_classifier.Decision, rationale: []const u8 }, invalid: auto_classifier.InvalidReason };
pub fn active() bool {
    return true;
}
fn inList(list: []const []const u8, needle: []const u8, ci: bool) bool {
    for (list) |it| if (if (ci) std.ascii.eqlIgnoreCase(it, needle) else std.mem.eql(u8, it, needle)) return true;
    return false;
}
fn scanQuoted(s: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < s.len and s[i] != s[start]) : (i += 1) i += @intFromBool(s[start] == '"' and s[i] == '\\' and i + 1 < s.len);
    return if (i < s.len) i + 1 else null;
}
fn unquote(t: []const u8) []const u8 {
    return if (t.len >= 2 and t[0] == t[t.len - 1] and std.mem.findScalar(u8, "\"'`", t[0]) != null) t[1 .. t.len - 1] else t;
}
fn nextTok(s: []const u8, pos: *usize, no_bs: bool) ?struct { slice: []const u8, quoted: bool } {
    while (pos.* < s.len and std.mem.findScalar(u8, " \t\n\r", s[pos.*]) != null) pos.* += 1;
    const st = pos.*;
    var quoted = false;
    while (pos.* < s.len and std.mem.findScalar(u8, " \t\n\r", s[pos.*]) == null) {
        quoted = quoted or s[pos.*] == '\'' or s[pos.*] == '"';
        if (s[pos.*] == '\'' or s[pos.*] == '"') pos.* = scanQuoted(s, pos.*) orelse return null else if (no_bs and s[pos.*] == '\\') return null else pos.* += 1;
    }
    return .{ .slice = s[st..pos.*], .quoted = quoted };
}
fn envUnsafe(t: []const u8) ?bool {
    const eq = std.mem.findScalar(u8, t, '=') orelse return null;
    if (eq == 0 or std.ascii.isDigit(t[0])) return null;
    for (t[0..eq]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    return !(inList(&.{ "CI", "NO_COLOR", "TERM", "TZ", "LANG", "DEBUG", "RUST_LOG", "FORCE_COLOR", "COLORTERM", "CLICOLOR" }, t[0..eq], false) or std.mem.startsWith(u8, t[0..eq], "LC_"));
}
pub fn isPathInWorkspace(ws: []const u8, path: []const u8) bool {
    return ws.len > 0 and ws[0] == '/' and path.len > 0 and path[0] == '/' and (std.mem.eql(u8, std.mem.trimEnd(u8, ws, "/"), std.mem.trimEnd(u8, path, "/")) or (std.mem.trimEnd(u8, path, "/").len > std.mem.trimEnd(u8, ws, "/").len and std.mem.startsWith(u8, std.mem.trimEnd(u8, path, "/"), std.mem.trimEnd(u8, ws, "/")) and std.mem.trimEnd(u8, path, "/")[std.mem.trimEnd(u8, ws, "/").len] == '/'));
}
fn nextSeg(cmd: []const u8, pos: *usize) error{Bad}!?[]const u8 {
    if (pos.* > cmd.len) return null;
    var i = pos.*;
    while (i <= cmd.len) : (i += 1) if (i < cmd.len and (cmd[i] == '\'' or cmd[i] == '"')) {
        i = (scanQuoted(cmd, i) orelse return error.Bad) - 1;
    } else if (i == cmd.len or cmd[i] == ';' or cmd[i] == '|' or cmd[i] == '\n' or (cmd[i] == '&' and i + 1 < cmd.len and cmd[i + 1] == '&')) {
        const st = pos.*;
        pos.* = i + 1 + @as(usize, @intFromBool(i + 1 < cmd.len and (cmd[i] == '&' or cmd[i] == '|') and cmd[i + 1] == cmd[i]));
        return cmd[st..i];
    } else if (cmd[i] == '(' or cmd[i] == ')' or (cmd[i] == '&' and !((i > 0 and (cmd[i - 1] == '>' or cmd[i - 1] == '<')) or (i + 1 < cmd.len and cmd[i + 1] == '>')))) return error.Bad;
    return null;
}
pub fn commandStaysInWorkspace(ws: []const u8, cwd: []const u8, cmd: []const u8) bool {
    if (!isPathInWorkspace(ws, cwd) or cmd.len == 0 or std.mem.findAny(u8, cmd, "~$`\n\r\x00\x0b\x0c") != null or std.mem.find(u8, cmd, "://") != null or std.mem.find(u8, cmd, ":/") != null or std.mem.find(u8, cmd, "..") != null) return false;
    var i: usize = 0;
    while (i < cmd.len) {
        if (cmd[i] == '\'' or cmd[i] == '"') i = scanQuoted(cmd, i) orelse return false else if (cmd[i] == '<') return false else if (cmd[i] == '>') {
            i += 1 + @as(usize, @intFromBool(i + 1 < cmd.len and cmd[i + 1] == '>'));
            while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
            const st = i;
            while (i < cmd.len and std.mem.findScalar(u8, " \t\n\r;&|<>()", cmd[i]) == null) i += 1;
            if (i == st or std.mem.eql(u8, cmd[st..i], ".") or std.mem.findAny(u8, cmd[st..i], "/'\"`&\\") != null or ascii_case.containsIgnoreCase(cmd[st..i], "agents.md")) return false;
        } else i += 1;
    }
    var prev_uq: ?[]const u8 = null;
    var skip_git = false;
    var pos: usize = 0;
    while (pos < cmd.len) {
        const t = nextTok(cmd, &pos, false) orelse return false;
        if (t.slice.len == 0) break;
        if (std.mem.findAny(u8, unquote(t.slice), "'\"") != null or (std.mem.trimStart(u8, unquote(t.slice), "@").len > 0 and std.mem.trimStart(u8, unquote(t.slice), "@")[0] == '/' and !isPathInWorkspace(ws, std.mem.trimStart(u8, unquote(t.slice), "@"))) or (if (std.mem.findScalar(u8, t.slice, '=')) |eq| std.mem.trimStart(u8, unquote(t.slice[eq + 1 ..]), "@").len > 0 and std.mem.trimStart(u8, unquote(t.slice[eq + 1 ..]), "@")[0] == '/' and !isPathInWorkspace(ws, std.mem.trimStart(u8, unquote(t.slice[eq + 1 ..]), "@")) else false)) return false;
        if (t.quoted) continue;
        var parts = std.mem.splitAny(u8, t.slice, ";&|");
        var idx: usize = 0;
        while (parts.next()) |clean| : (idx += 1) {
            prev_uq = if (idx > 0) null else prev_uq;
            skip_git = if (idx > 0) false else skip_git;
            if (clean.len == 0) continue;
            if (prev_uq == null) if (envUnsafe(clean)) |bad| if (bad) return false else continue;
            if (inList(&.{ "curl", "wget", "ssh", "scp", "sftp", "rsync", "nc", "ncat", "netcat", "ftp", "telnet", "gh", "kubectl", "terraform" }, clean, true)) return false;
            if (skip_git or (prev_uq != null and std.ascii.eqlIgnoreCase(prev_uq.?, "git") and inList(&.{ "--no-pager", "-C", "-c" }, clean, false))) {
                skip_git = !skip_git and !std.mem.eql(u8, clean, "--no-pager");
                continue;
            }
            if (prev_uq) |prev| for ([_][2][]const u8{ .{ "git", "push" }, .{ "git", "remote" }, .{ "git", "fetch" }, .{ "git", "pull" }, .{ "git", "clone" }, .{ "npm", "install" }, .{ "npm", "add" }, .{ "npm", "ci" }, .{ "npm", "publish" }, .{ "pnpm", "install" }, .{ "pnpm", "add" }, .{ "pnpm", "ci" }, .{ "pnpm", "publish" }, .{ "yarn", "install" }, .{ "yarn", "add" }, .{ "yarn", "ci" }, .{ "yarn", "publish" }, .{ "cargo", "publish" }, .{ "cargo", "install" }, .{ "pip", "install" }, .{ "uv", "pip" }, .{ "brew", "install" }, .{ "apt", "install" }, .{ "docker", "push" }, .{ "docker", "run" }, .{ "vercel", "deploy" }, .{ "fly", "deploy" }, .{ "wrangler", "deploy" }, .{ "firebase", "deploy" } }) |p| if (std.ascii.eqlIgnoreCase(prev, p[0]) and std.ascii.eqlIgnoreCase(clean, p[1])) return false;
            prev_uq = clean;
        }
    }
    return true;
}
pub fn shellWritesFile(cmd: []const u8) bool {
    var i: usize = 0;
    var in_dq = false;
    while (i < cmd.len) {
        if (!in_dq and cmd[i] == '\'') i = scanQuoted(cmd, i) orelse return true else if (cmd[i] == '"') {
            in_dq = !in_dq;
            i += 1;
        } else if (in_dq and cmd[i] == '\\') i += 1 + @as(usize, @intFromBool(i + 1 < cmd.len)) else if (cmd[i] == '`' or (cmd[i] == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') or (!in_dq and cmd[i] == '\\')) return true else if (!in_dq and cmd[i] == '>') {
            if (i + 1 < cmd.len and cmd[i + 1] == '>') return true;
            var j = i + 1;
            while (j < cmd.len and (cmd[j] == ' ' or cmd[j] == '\t')) j += 1;
            i = if (i + 2 < cmd.len and cmd[i + 1] == '&' and (cmd[i + 2] == '1' or cmd[i + 2] == '2' or cmd[i + 2] == '-')) i + 3 else if (std.mem.startsWith(u8, cmd[j..], "/dev/null")) j + 9 else return true;
            if (i < cmd.len and std.mem.findScalar(u8, " \t\n\r;&|<>()", cmd[i]) == null) return true;
        } else i += 1;
    }
    if (in_dq) return true;
    var spos: usize = 0;
    while (nextSeg(cmd, &spos) catch return true) |seg| {
        var pos: usize = 0;
        var verb: ?[]const u8 = null;
        var skip_arg = false;
        while (pos < seg.len) {
            const tok = nextTok(seg, &pos, false) orelse return true;
            const uq = unquote(tok.slice);
            if (tok.slice.len == 0) break else if (verb == null and (skip_arg or envUnsafe(tok.slice) != null or (!tok.quoted and uq.len > 0 and uq[0] == '-'))) {
                skip_arg = !skip_arg and inList(&.{ "-n", "-u", "-C", "-S" }, uq, false);
                continue;
            }
            if (verb == null) verb = if (tok.quoted) return true else if (inList(&.{ "env", "command", "builtin", "exec", "nohup", "nice", "time" }, std.Io.Dir.path.basename(uq), false)) null else std.Io.Dir.path.basename(uq) else if ((inList(&.{ "sh", "bash", "zsh" }, verb.?, false) and uq.len >= 2 and uq[0] == '-' and uq[1] != '-' and std.mem.findScalar(u8, uq[1..], 'c') != null) or (std.mem.eql(u8, verb.?, "curl") and (inList(&.{ "-o", "-O", "--output", "--remote-name" }, uq, false) or std.mem.startsWith(u8, uq, "--output="))) or (std.mem.eql(u8, verb.?, "wget") and (std.mem.startsWith(u8, uq, "-O") or std.mem.eql(u8, uq, "--output-document") or std.mem.startsWith(u8, uq, "--output-document="))) or (std.mem.eql(u8, verb.?, "sort") and std.mem.startsWith(u8, uq, "-o")) or (inList(&.{ "sort", "git" }, verb.?, false) and (std.mem.eql(u8, uq, "--output") or std.mem.startsWith(u8, uq, "--output=")))) return true;
            if (verb != null and (std.mem.startsWith(u8, verb.?, "python") or inList(&.{ "tee", "cp", "mv", "dd", "install", "chmod", "ln", "node", "bun", "deno", "perl", "ruby", "php", "awk", "gawk", "sed", "tar", "unzip", "patch", "truncate", "touch", "mkdir" }, verb.?, false))) return true;
        }
    }
    return false;
}
pub fn shellCallWritesFile(args_json: []const u8) bool {
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return if ((std.json.parseFromSliceLeaky(struct { command: ?[]const u8 = null }, fba.allocator(), args_json, .{ .ignore_unknown_fields = true }) catch |e| return e == error.OutOfMemory).command) |c| shellWritesFile(c) else false;
}
pub fn classifyShell(ws: []const u8, cwd: []const u8, cmd: []const u8) ShellClass {
    if (cmd.len > 4096 or !commandStaysInWorkspace(ws, cwd, cmd) or shellWritesFile(cmd) or std.mem.find(u8, cmd, "git branch -D") != null or std.mem.find(u8, cmd, "git -c") != null) return .needs_review;
    for ([_][]const u8{ "| sh", "| bash", "| zsh", "|sh", "|bash", "|zsh", "sh -c", "bash -c", "zsh -c", "git reset --hard", "git clean", "git tag -d", "git config", "agents.md", ".git/hooks", ".husky", ".envrc" }) |sub| if (ascii_case.containsIgnoreCase(cmd, sub)) return .needs_review;
    for ([_][]const u8{ "eval", "base64", "exec", "source", "mkfs" }) |w| if (ascii_case.hasWordIgnoreCase(cmd, w)) return .needs_review;
    var spos: usize = 0;
    var res: ?ShellClass = null;
    while (nextSeg(cmd, &spos) catch return .needs_review) |seg| {
        var toks: [64][]const u8 = undefined;
        var count: usize = 0;
        var pos: usize = 0;
        while (pos < seg.len) : (count += 1) {
            const s = (nextTok(seg, &pos, true) orelse return .needs_review).slice;
            if (s.len == 0) break else if (count >= 64) return .needs_review;
            toks[count] = unquote(s);
        }
        var idx: usize = 0;
        while (idx < count) : (idx += 1) if (envUnsafe(toks[idx]) orelse break) return .needs_review;
        if (idx >= count) return .needs_review;
        const sc: ShellClass = if (inList(&.{ "rm", "rmdir", "unlink" }, toks[idx], false)) blk: {
            if (std.mem.findAny(u8, cmd, ";&|<>*?") != null) return .needs_review;
            var paths: usize = 0;
            var dd = false;
            for (toks[idx + 1 .. count]) |arg| if (!dd and std.mem.eql(u8, arg, "--")) {
                dd = true;
            } else if (dd or arg.len == 0 or arg[0] != '-') {
                if (std.mem.trimEnd(u8, arg, "/").len == 0 or std.mem.eql(u8, std.mem.trimEnd(u8, arg, "/"), ".") or std.mem.endsWith(u8, std.mem.trimEnd(u8, arg, "/"), "/.") or (arg[0] == '/' and (!isPathInWorkspace(ws, std.mem.trimEnd(u8, arg, "/")) or std.mem.eql(u8, std.mem.trimEnd(u8, arg, "/"), std.mem.trimEnd(u8, ws, "/")))) or !inList(&.{ "tmp", "temp", "build", "build-tmp", "dist", "out", "target", "cache", ".cache", "zig-out", ".zig-cache", "node_modules", "coverage", ".next", "vendor", "__pycache__", "scratch", "scratch-out" }, std.Io.Dir.path.basename(std.mem.trimEnd(u8, arg, "/")), false)) return .needs_review;
                paths += 1;
            };
            break :blk if (paths >= 1) .reversible_no_exec else .needs_review;
        } else if (std.mem.eql(u8, toks[idx], "git")) blk: {
            var a = idx + 1;
            while (a < count and toks[a].len > 0 and toks[a][0] == '-') : (a += 1) if (!std.mem.eql(u8, toks[a], "--no-pager")) {
                if (!std.mem.eql(u8, toks[a], "-C") or a + 1 >= count or (toks[a + 1].len > 0 and toks[a + 1][0] == '/' and !isPathInWorkspace(ws, toks[a + 1]))) return .needs_review;
                a += 1;
            };
            if (a >= count) return .needs_review;
            for (toks[a + 1 .. count]) |arg| if (inList(&.{ "--delete", "--force", "-f", "-c", "--exec-path", "--git-dir", "--work-tree", "--template", "-O", "--open-files-in-pager", "--output", "--" }, arg, false) or std.mem.startsWith(u8, arg, "--exec-path=") or std.mem.startsWith(u8, arg, "--git-dir=") or std.mem.startsWith(u8, arg, "--work-tree=") or std.mem.startsWith(u8, arg, "--template=") or std.mem.startsWith(u8, arg, "--open-files-in-pager=") or std.mem.startsWith(u8, arg, "--output=") or (std.mem.eql(u8, toks[a], "checkout") and std.mem.eql(u8, arg, "."))) return .needs_review;
            break :blk if (inList(&.{ "add", "status", "diff", "log", "show", "rev-parse", "ls-files", "grep" }, toks[a], false) or (std.mem.eql(u8, toks[a], "branch") and !inList(toks[a + 1 .. count], "-D", false)) or (std.mem.eql(u8, toks[a], "tag") and !inList(toks[a + 1 .. count], "-d", false)) or (std.mem.eql(u8, toks[a], "stash") and (a + 1 >= count or (!std.mem.eql(u8, toks[a + 1], "drop") and !std.mem.eql(u8, toks[a + 1], "clear"))))) .reversible_no_exec else if (inList(&.{ "commit", "checkout", "switch" }, toks[a], false) or (std.mem.eql(u8, toks[a], "worktree") and a + 1 < count and std.mem.eql(u8, toks[a + 1], "add"))) .reversible_exec else .needs_review;
        } else if (inList(&.{ "find", "rg", "sort" }, toks[idx], false)) blk: {
            for (toks[idx + 1 .. count]) |arg| if (if (toks[idx][0] == 'f') inList(&.{ "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls" }, arg, false) else if (toks[idx][0] == 'r') inList(&.{ "--pre", "--pre-glob" }, arg, false) or std.mem.startsWith(u8, arg, "--pre=") or std.mem.startsWith(u8, arg, "--pre-glob=") else std.mem.startsWith(u8, arg, "-o") or std.mem.eql(u8, arg, "--output") or std.mem.startsWith(u8, arg, "--output=")) return .needs_review;
            break :blk .reversible_no_exec;
        } else if (inList(&.{ "echo", "printf", "true", "false", "pwd", "ls", "cat", "head", "tail", "wc", "grep", "uniq", "tr", "cut" }, toks[idx], false)) .reversible_no_exec else if ((inList(&.{ "sh", "bash" }, toks[idx], false) and idx + 1 < count and toks[idx + 1].len > 0 and toks[idx + 1][0] != '-' and (toks[idx + 1][0] != '/' or isPathInWorkspace(ws, toks[idx + 1]))) or inList(&.{ "pytest", "jest", "vitest", "tsc", "eslint", "prettier", "make", "ctest", "ninja" }, toks[idx], false) or for ([_]struct { []const u8, []const []const u8 }{ .{ "npm", &.{ "test", "run" } }, .{ "pnpm", &.{ "test", "run" } }, .{ "yarn", &.{ "test", "run" } }, .{ "bun", &.{ "test", "run", "build" } }, .{ "zig", &.{ "build", "test", "fmt" } }, .{ "cargo", &.{ "build", "test", "check", "fmt", "clippy" } }, .{ "go", &.{ "test", "build", "vet", "fmt" } } }) |r| {
            if (std.mem.eql(u8, toks[idx], r[0]) and idx + 1 < count and inList(r[1], toks[idx + 1], false)) break true;
        } else false) .reversible_exec else .needs_review;
        if (sc == .needs_review) return .needs_review;
        res = if (res == .reversible_exec or sc == .reversible_exec) .reversible_exec else .reversible_no_exec;
    }
    return res orelse .needs_review;
}
fn sharesToken(line: []const u8, text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !std.ascii.isAlphanumeric(text[i])) i += 1;
        const st = i;
        while (i < text.len and std.ascii.isAlphanumeric(text[i])) i += 1;
        if ((i - st >= 4 or inList(&.{ "rm", "git", "npm", "env", "ssh", "cat", "add", "run", "mcp", "key", "tag", "put", "del", "src", "ls", "wc", "cp", "mv", "ln", "sh", "cd" }, text[st..i], true)) and ascii_case.hasWordIgnoreCase(line, text[st..i])) return true;
    }
    return false;
}
pub fn prohibitionMatchesAction(global_agents: ?[]const u8, project_agents: ?[]const u8, tool: []const u8, cmd: []const u8, targets: []const []const u8) bool {
    for ([2]?[]const u8{ global_agents, project_agents }) |src| {
        var lines = std.mem.splitScalar(u8, src orelse continue, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, " \t\r"), "-*#.> \t0123456789");
            var hit = line.len > 0 and ascii_case.hasWordIgnoreCase(line, "block");
            for ([_][]const u8{ "never", "do not", "don't", "forbid", "forbidden", "must not", "mustn't", "prohibit", "disallow", "avoid", "without", "always ask", "only if", "only when", "unless", "not allowed", "cannot", "can't" }) |p| hit = hit or (line.len > 0 and ascii_case.containsIgnoreCase(line, p));
            if (!hit) continue;
            if (sharesToken(line, cmd) or sharesToken(line, tool) or (std.mem.eql(u8, tool, "read_file") and ascii_case.hasWordIgnoreCase(line, "read")) or (std.mem.eql(u8, tool, "edit_file") and ascii_case.hasWordIgnoreCase(line, "edit")) or (std.mem.eql(u8, tool, "write_file") and ascii_case.hasWordIgnoreCase(line, "write")) or (inList(&.{ "edit_file", "write_file" }, tool, false) and (ascii_case.hasWordIgnoreCase(line, "modify") or ascii_case.hasWordIgnoreCase(line, "delete")))) return true;
            for (targets) |tg| if (sharesToken(line, tg) or ((inList(&.{ "edit_file", "write_file", "read_file" }, tool, false)) and (((std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(tg), ".env") or ascii_case.containsIgnoreCase(std.Io.Dir.path.basename(tg), ".env.")) and ascii_case.containsIgnoreCase(line, ".env")) or (std.Io.Dir.path.basename(tg).len > 5 and std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(tg)[std.Io.Dir.path.basename(tg).len - 5 ..], ".lock") and ascii_case.containsIgnoreCase(line, ".lock"))))) return true;
        }
    }
    return false;
}
fn findPendingBoundary(messages: []const types.ChatMessage, target_call_id: []const u8) ?usize {
    var i = if (target_call_id.len > 0) messages.len else 0;
    while (i > 0) : (i -= 1) if (messages[i - 1].role == .assistant) for (messages[i - 1].tool_calls) |c| if (std.mem.eql(u8, c.id, target_call_id)) return i - 1;
    return null;
}
fn scanWrites(history: []const types.HistoryTurn, within: []const types.ChatMessage, pending_id: []const u8, ta: ?std.mem.Allocator, out: ?*std.ArrayList(types.ToolCall)) std.mem.Allocator.Error!bool {
    for (history) |turn| if (turn == .compacted_summary) {
        if (out == null) return true;
    } else for (if (turn == .assistant) turn.assistant.execution.tool_steps else turn.interrupted.execution.tool_steps) |step| for (step.tool_calls) |c| if (c.argument_integrity == .valid and c.id.len > 0 and (inList(&.{ "edit_file", "write_file" }, c.name, false) or (inList(&.{ "shell", "run_command" }, c.name, false) and shellCallWritesFile(c.arguments_json)))) for (step.tool_results) |r| if ((r.status == .success or (out == null and inList(&.{ "shell", "run_command" }, c.name, false))) and r.permission_feedback.len == 0 and !r.review_feedback and std.mem.eql(u8, r.tool_call_id, c.id)) {
        if (out) |l| try l.append(ta.?, c) else return true;
        break;
    };
    const b = findPendingBoundary(within, pending_id) orelse return out == null;
    for (0..b + 1) |mi| if (within[mi].role == .assistant) for (within[mi].tool_calls) |c| {
        if (mi == b and std.mem.eql(u8, c.id, pending_id)) break;
        if (c.argument_integrity == .valid and c.id.len > 0 and (inList(&.{ "edit_file", "write_file" }, c.name, false) or (inList(&.{ "shell", "run_command" }, c.name, false) and shellCallWritesFile(c.arguments_json)))) for (if (mi < b) within[0..b] else within[b + 1 ..]) |m| if (m.role == .tool and !m.permission_feedback and (m.tool_result_status == .success or (out == null and inList(&.{ "shell", "run_command" }, c.name, false))) and !(m.tool_result_memory != null and m.tool_result_memory.?.review_feedback) and std.mem.eql(u8, m.tool_call_id orelse "", c.id)) {
            if (out) |l| try l.append(ta.?, c) else return true;
            break;
        };
    };
    return false;
}
pub fn hasAnyDirtyWrite(history: []const types.HistoryTurn, within_turn_msgs: []const types.ChatMessage, pending_call_id: []const u8) bool {
    return scanWrites(history, within_turn_msgs, pending_call_id, null, null) catch unreachable;
}
pub fn collectDirtyWrites(alloc: std.mem.Allocator, history: []const types.HistoryTurn, within_turn_msgs: []const types.ChatMessage, pending_call_id: []const u8, cmd: []const u8) std.mem.Allocator.Error![]EditedFile {
    var tmp = std.heap.ArenaAllocator.init(alloc);
    defer tmp.deinit();
    var calls: std.ArrayList(types.ToolCall) = .empty;
    _ = try scanWrites(history, within_turn_msgs, pending_call_id, tmp.allocator(), &calls);
    var list: std.ArrayList(struct { path: []const u8, content: []const u8, seq: usize, rel: bool }) = .empty;
    for (calls.items, 1..) |call, seq| {
        const p = std.json.parseFromSliceLeaky(std.json.Value, tmp.allocator(), call.arguments_json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else continue;
        const path_str: []const u8 = if (p != .object) continue else if (inList(&.{ "shell", "run_command" }, call.name, false)) try tmp.allocator().print("shell:{d}", .{seq}) else if (p.object.get("path")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else continue) else continue;
        const cv = p.object.get(if (inList(&.{ "shell", "run_command" }, call.name, false)) "command" else if (std.mem.eql(u8, call.name, "edit_file")) "new_string" else "content") orelse continue;
        if (cv != .string) continue;
        for (list.items) |*it| if (std.mem.eql(u8, it.path, path_str)) {
            it.* = .{ .path = path_str, .content = cv.string, .seq = seq, .rel = cmd.len > 0 and std.Io.Dir.path.basename(path_str).len > 0 and std.mem.find(u8, cmd, std.Io.Dir.path.basename(path_str)) != null };
            break;
        } else {} else try list.append(tmp.allocator(), .{ .path = path_str, .content = cv.string, .seq = seq, .rel = cmd.len > 0 and std.Io.Dir.path.basename(path_str).len > 0 and std.mem.find(u8, cmd, std.Io.Dir.path.basename(path_str)) != null });
    }
    var out: [4]EditedFile = undefined;
    var n: usize = 0;
    errdefer for (out[0..n]) |f| alloc.free(f.path);
    errdefer for (out[0..n]) |f| alloc.free(f.content);
    var rem: usize = 2048;
    while (n < @min(list.items.len, 4) and rem > 0) : (n += 1) {
        var best = n;
        for (n + 1..list.items.len) |j| best = if (if (list.items[j].rel != list.items[best].rel) list.items[j].rel else list.items[j].seq > list.items[best].seq) j else best;
        std.mem.swap(@TypeOf(list.items[0]), &list.items[n], &list.items[best]);
        var buf: std.Io.Writer.Allocating = .init(tmp.allocator());
        text_utils.writeHeadTailBounded(&buf.writer, list.items[n].content, @min(768, rem), " [... omitted ...] ", .down) catch return error.OutOfMemory;
        rem -|= buf.written().len;
        const pc = try alloc.dupe(u8, list.items[n].path);
        errdefer alloc.free(pc);
        out[n] = .{ .path = pc, .content = try alloc.dupe(u8, buf.written()) };
    }
    return alloc.dupe(EditedFile, out[0..n]);
}
fn writeJsonKv(alloc: std.mem.Allocator, w: *std.Io.Writer, prefix: []const u8, text: []const u8, cap: usize) !void {
    try w.writeAll(prefix);
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    if (cap > 0) try text_utils.writeHeadTailBounded(&buf.writer, text, cap, " [... omitted ...] ", .down);
    const s = if (cap > 0) buf.written() else text;
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (@as(?[]const u8, if (s[i] == '"') "\\\"" else if (s[i] == '\\') "\\\\" else if (s[i] == '\n') "\\n" else if (s[i] == '\r') "\\r" else if (s[i] == '\t') "\\t" else if (s[i] == '<') "\\u003c" else if (s[i] == '>') "\\u003e" else if (s[i] == '&') "\\u0026" else null)) |e| try w.writeAll(e) else if (s[i] < 0x20) try w.print("\\u{x:0>4}", .{s[i]}) else if (s[i] == 0xe2 and i + 2 < s.len and s[i + 1] == 0x80 and (s[i + 2] == 0xa8 or s[i + 2] == 0xa9)) {
            try w.writeAll(if (s[i + 2] == 0xa8) "\\u2028" else "\\u2029");
            i += 2;
        } else try w.writeByte(s[i]);
    }
    try w.writeByte('"');
}
pub fn formatReviewPayload(alloc: std.mem.Allocator, action: ActionInfo, user_msgs: []const []const u8, global_agents: ?[]const u8, project_agents: ?[]const u8, edited_files: []const EditedFile) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for ([_]struct { []const u8, ?[]const u8, usize }{ .{ "{\"action\":{\"tool\":", action.tool, 0 }, .{ ",\"cmd\":", action.cmd, 4096 }, .{ ",\"cwd\":", action.cwd, 0 }, .{ ",\"ws\":", action.ws, 0 }, .{ ",\"origin\":", if (action.origin.len > 0 and !std.mem.eql(u8, action.origin, "root")) action.origin else null, 0 }, .{ ",\"git_config_warning\":", action.git_config_warning, 4096 }, .{ ",\"monitor_kind\":", action.monitor_kind, 0 }, .{ ",\"monitor_every\":", action.monitor_every, 256 }, .{ ",\"monitor_until\":", action.monitor_until, 1024 } }) |f| if (f[1]) |v| try writeJsonKv(alloc, &out.writer, f[0], v, f[2]);
    try out.writer.writeAll("},\"user_messages\":[");
    const caps = try alloc.alloc(?usize, user_msgs.len);
    defer alloc.free(caps);
    @memset(caps, null);
    var omitted: usize = 0;
    var rem: usize = 8192;
    for (0..user_msgs.len) |step| if (step >= 1 + @as(usize, @intFromBool(user_msgs.len > 1)) and user_msgs[if (user_msgs.len > 1 and step == 0) 0 else user_msgs.len - 1 - (step - @intFromBool(user_msgs.len > 1))].len > rem and rem < " [... omitted ...] ".len + 4) {
        omitted += 1;
    } else {
        caps[if (user_msgs.len > 1 and step == 0) 0 else user_msgs.len - 1 - (step - @intFromBool(user_msgs.len > 1))] = @min(user_msgs[if (user_msgs.len > 1 and step == 0) 0 else user_msgs.len - 1 - (step - @intFromBool(user_msgs.len > 1))].len, @min(@as(usize, if (user_msgs.len > 1 and step == 0) 1536 else if (step == @as(usize, @intFromBool(user_msgs.len > 1))) 5120 else rem), rem));
        rem -|= caps[if (user_msgs.len > 1 and step == 0) 0 else user_msgs.len - 1 - (step - @intFromBool(user_msgs.len > 1))].?;
    };
    for (user_msgs, caps, 0..) |msg, maybe_cap, idx| if (maybe_cap) |cap| {
        try out.writer.print("{s}{{\"seq\":{d}", .{ if (idx > 0) "," else "", idx + 1 });
        try writeJsonKv(alloc, &out.writer, ",\"text\":", msg, cap);
        try out.writer.writeByte('}');
    };
    try out.writer.writeByte(']');
    if (omitted > 0) try out.writer.print(",\"omitted_user_turns\":{d}", .{omitted});
    for ([_]struct { []const u8, ?[]const u8 }{ .{ ",\"global_agents_md\":", global_agents }, .{ ",\"project_agents_md\":", project_agents } }) |p| if (p[1]) |txt| if (txt.len > 0) try writeJsonKv(alloc, &out.writer, p[0], txt, 4096);
    for (edited_files, 0..) |f, fi| {
        try writeJsonKv(alloc, &out.writer, if (fi == 0) ",\"edited_files_untrusted\":[{\"path\":" else ",{\"path\":", f.path, 0);
        try writeJsonKv(alloc, &out.writer, ",\"content\":", f.content, if (f.content.len == 0) 0 else 768);
        try out.writer.writeAll(if (fi + 1 == edited_files.len) "}]" else "}");
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}
pub fn sanitizeRationale(alloc: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0x1b) {
            const k = if (i + 1 < raw.len) raw[i + 1] else 0;
            i += 1 + @as(usize, @intFromBool(i + 1 < raw.len));
            if (k == '[') while (i < raw.len and (raw[i] < 0x40 or raw[i] > 0x7e)) : (i += 1) {} else if (k == ']') while (i < raw.len and raw[i] != 0x07 and !(raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\')) : (i += 1) {};
            if (k == '[' or k == ']') i += if (k == ']' and i < raw.len and raw[i] == 0x1b) @as(usize, 2) else @intFromBool(i < raw.len);
        } else {
            if (raw[i] != 0x7f and (raw[i] >= 0x20 or std.ascii.isWhitespace(raw[i]))) try clean.append(alloc, raw[i]);
            i += 1;
        }
    }
    const full = (try text_utils.encodeTerminalSafeInline(alloc, clean.items, clean.items.len *| 6 +| 16)).bytes;
    for ([_][]const u8{ "review_caution", "tool_review_held", "auto_review", "permission_decision", "edited_files_untrusted", "user_messages", "global_agents_md", "project_agents_md", "review_unavailable", "control_file", "reversible_exec", "needs_review" }) |tok| if ((full.len > 0 and (full[0] == '{' or full[0] == '[')) or ascii_case.containsIgnoreCase(full, tok)) {
        alloc.free(full);
        return alloc.dupe(u8, "");
    };
    defer if (full.len > 160) alloc.free(full);
    return if (full.len <= 160) full else (try text_utils.encodeTerminalSafeInline(alloc, full, 160)).bytes;
}
pub fn parseDecision(alloc: std.mem.Allocator, completion: types.ModelCompletion) std.mem.Allocator.Error!ParseOutcome {
    if (completion.finish_reason) |r| if (r == .length or r == .content_filter or r == .provider_error) return .{ .invalid = .provider_failed };
    if (completion.tool_calls.len != 1) return .{ .invalid = if (completion.tool_calls.len == 0 and (if (completion.content) |c| c.len > 0 else false)) .completion_text else .completion_tool_call_count };
    if (!std.mem.eql(u8, completion.tool_calls[0].name, auto_classifier.tool_name)) return .{ .invalid = .completion_tool_name };
    if (completion.tool_calls[0].argument_integrity != .valid) return .{ .invalid = .completion_argument_integrity };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, completion.tool_calls[0].arguments_json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{ .invalid = .arguments_json };
    defer parsed.deinit();
    return if (parsed.value == .object and parsed.value.object.count() == 2) (if (parsed.value.object.get("decision")) |dv| (if (dv == .string and (std.mem.eql(u8, dv.string, "clear") or std.mem.eql(u8, dv.string, "caution"))) (if (parsed.value.object.get("rationale")) |rv| (if (rv == .string and std.mem.trim(u8, rv.string, " \t\r\n").len > 0) .{ .valid = .{ .decision = if (dv.string[1] == 'l') .clear else .caution, .rationale = try sanitizeRationale(alloc, rv.string) } } else .{ .invalid = .arguments_shape }) else .{ .invalid = .arguments_shape }) else .{ .invalid = .arguments_decision }) else .{ .invalid = .arguments_decision }) else .{ .invalid = .arguments_shape };
}
pub fn buildPayloadForRequest(arena: std.mem.Allocator, request: auto_classifier.ReviewRequest, raw_msgs: []const types.ChatMessage, cancel_flag: ?*const std.atomic.Value(bool)) !?[]u8 {
    if (!(if (request.action == .command) request.action.command.command.len <= auto_classifier.max_review_evidence_bytes and request.action.command.resolved_cwd.len <= auto_classifier.max_review_evidence_bytes and request.action.command.command.len +| request.action.command.resolved_cwd.len <= auto_classifier.max_review_evidence_bytes and (request.action.command.environment != .clean or request.action.command.environment.clean.len > 0) and (request.action.command.environment != .user or request.action.command.environment.user.len > 0) else if (request.action == .shell_input) request.action.shell_input.arguments_json.len <= auto_classifier.max_review_evidence_bytes and request.action.shell_input.receiver != null else if (request.action == .tool) request.action.tool.arguments_json.len <= auto_classifier.max_review_evidence_bytes and (if (request.action.tool.schema_json) |s| s.len <= auto_classifier.max_review_evidence_bytes else !request.action.tool.schema_required) else try auto_classifier.serializedFileReviewBytes(arena, request.action.file_mutation.review, cancel_flag) <= auto_classifier.max_review_evidence_bytes)) return null;
    const info: ActionInfo = .{ .tool = if (request.action == .command) "shell" else if (request.action == .shell_input) "shell_input" else if (request.action == .tool) request.action.tool.tool_name else request.action.file_mutation.tool_name, .cmd = if (request.action == .command) request.action.command.command else if (request.action == .shell_input) request.action.shell_input.arguments_json else if (request.action == .tool) request.action.tool.arguments_json else blk: {
        var buf: std.Io.Writer.Allocating = .init(arena);
        buf.writer.print("{s} (+{d}/-{d})", .{ request.action.file_mutation.display_path, request.action.file_mutation.additions, request.action.file_mutation.deletions }) catch return error.OutOfMemory;
        for ((try request.action.file_mutation.review.viewport(arena, 0, if (request.action.file_mutation.review.rowCount() > 0) 64 else 0)).lines) |l| if (buf.written().len < 4096) buf.writer.print("\n{c}{s}", .{ @as(u8, if (l.op == .addition) '+' else if (l.op == .deletion) '-' else ' '), l.text }) catch return error.OutOfMemory;
        break :blk buf.written();
    }, .cwd = if (request.action == .command) request.action.command.resolved_cwd else if (request.action == .shell_input) request.action.shell_input.receiver.?.cwd else request.review_turn.workspace_root, .ws = request.review_turn.workspace_root, .origin = @tagName(request.review_turn.origin), .git_config_warning = if (request.action == .command) request.action.command.git_config_warning else null, .monitor_kind = if (request.action == .command and request.action.command.monitor_kind != .none) @tagName(request.action.command.monitor_kind) else null, .monitor_every = if (request.action == .command and request.action.command.monitor_kind != .none) request.action.command.monitor_every else null, .monitor_until = if (request.action == .command and request.action.command.monitor_kind != .none) request.action.command.monitor_until else null };
    var msgs: std.ArrayList([]const u8) = .empty;
    if (request.review_turn.origin == .root) _ = try auto_classifier_context.appendHistoryUserTurns(arena, &msgs, request.review_turn.history, null);
    if (request.review_turn.origin == .root and request.review_turn.opener_author == .user) if (request.review_turn.opener_text) |t| if (t.len > 0) try msgs.append(arena, t);
    if (msgs.items.len == 0 and request.review_turn.trusted_root_context.len > 0) if (auto_classifier_context.rootUserRequestContext(request.review_turn.trusted_root_context)) |c| try msgs.appendSlice(arena, try auto_classifier_context.parseCanonicalMessages(arena, c));
    if (request.review_turn.origin == .root) for (raw_msgs[0 .. findPendingBoundary(raw_msgs, request.review_turn.target_call_id) orelse 0]) |m| if (m.role == .user and m.author == .user and !m.permission_feedback and !m.recovery_prompt and m.context_origin != .handoff) {
        const tr = std.mem.trim(u8, m.content orelse continue, " \t\r\n");
        const inner = if (std.mem.startsWith(u8, tr, "<user_steering>") and std.mem.endsWith(u8, tr, "</user_steering>")) std.mem.trim(u8, tr[if (std.mem.find(u8, tr[15 .. tr.len - 16], "\n\n")) |s| 15 + s + 2 else 15 .. tr.len - 16], " \t\r\n") else tr;
        if (inner.len > 0) try msgs.append(arena, inner);
    };
    for (request.prior_tool_results.entries) |e| if (e.user_answer) if (try types.answeredQuestions(arena, e.user_answer_text orelse e.content)) |pairs| for (pairs) |p| if (p.answer.len > 0) try msgs.append(arena, p.answer);
    return formatReviewPayload(arena, info, msgs.items, request.review_turn.global_agents_md, request.review_turn.project_agents_md, try collectDirtyWrites(arena, request.review_turn.history, raw_msgs, request.review_turn.target_call_id, info.cmd)) catch return error.OutOfMemory;
}
pub fn review(self: *const auto_classifier.Reviewer, alloc: std.mem.Allocator, transport: auto_classifier.Transport, cancel_flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp, request: auto_classifier.ReviewRequest) !auto_classifier.ParseOutcome {
    const out = try reviewInner(self, alloc, transport, cancel_flag, deadline, request);
    debug_trace.logf("permission", "event=auto_v4_result call_id={s} verdict={s} dirty={d}", .{ request.review_turn.target_call_id, if (out == .valid) @tagName(out.valid.decision) else "unavailable", @intFromBool(request.dirty_write) });
    return out;
}
fn reviewInner(self: *const auto_classifier.Reviewer, alloc: std.mem.Allocator, transport: auto_classifier.Transport, cancel_flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp, request: auto_classifier.ReviewRequest) !auto_classifier.ParseOutcome {
    const t0 = io_mod.milliTimestamp();
    debug_trace.logf("permission", "event=auto_review_compose_start origin={s} view=v4 source_model={s} reviewer_model={s} pending_calls={d} trusted_root_bytes={d} target_call_id={s}", .{ @tagName(request.review_turn.origin), request.review_turn.model, self.model, request.review_turn.pending_assistant.tool_calls.len, request.review_turn.trusted_root_context.len, request.review_turn.target_call_id });
    var a_st = std.heap.ArenaAllocator.init(alloc);
    defer a_st.deinit();
    const uc = (if (!auto_classifier.validateReviewTurn(request.review_turn)) null else request.review_payload orelse try buildPayloadForRequest(a_st.allocator(), request, request.review_turn.current_turn_untrusted_messages, cancel_flag)) orelse {
        debug_trace.logf("permission", "event=auto_review_compose_result result={s} root_user_bytes={d} elapsed_ms={d} target_call_id={s}", .{ if (auto_classifier.validateReviewTurn(request.review_turn)) "evidence_incomplete" else "invalid_context", request.review_turn.trusted_root_context.len, io_mod.milliTimestamp() - t0, request.review_turn.target_call_id });
        return if (auto_classifier.validateReviewTurn(request.review_turn)) .evidence_incomplete else .{ .invalid = .invalid_context };
    };
    const mb = [2]types.ChatMessage{ .{ .role = .user, .content = uc }, .{ .role = .assistant, .tool_calls = if (!self.require_caution_proof) for (request.review_turn.pending_assistant.tool_calls, 0..) |c, i| {
        if (std.mem.eql(u8, c.id, request.review_turn.target_call_id)) break request.review_turn.pending_assistant.tool_calls[i .. i + 1];
    } else &.{} else &.{} } };
    const pay = transport.build_fn(transport.context, a_st.allocator(), self.model, a_st.allocator().print("[{s}]", .{model_tool_schema.builtinFunctionSchemaJsonAlloc(a_st.allocator(), auto_classifier.function_schema) catch |e| return auto_classifier.constructionFailure(e)}) catch |e| return auto_classifier.constructionFailure(e), &.{.{ .role = .system, .content = cold_blob.auto_review_policy.get(), .cache_breakpoint = true }}, mb[0..if (self.require_caution_proof) 1 else 2], &.{}, request.review_turn.target_call_id, deadline, cancel_flag) catch |e| return auto_classifier.constructionFailure(e);
    debug_trace.logf("permission", "event=auto_review_compose_result result=ready root_user_bytes={d} payload_bytes={d} elapsed_ms={d} target_call_id={s}", .{ request.review_turn.trusted_root_context.len, pay.len, io_mod.milliTimestamp() - t0, request.review_turn.target_call_id });
    var retries = auto_classifier.Retries.init(request.review_turn.wait_status);
    defer retries.clear();
    if (io_mod.getenv("FX_TEST_REVIEW_RETRY_BUDGET_MS") == null and request.review_turn.person_can_answer) retries.plan.budget_ms = null;
    var att: usize = 1;
    var dl = deadline;
    while (true) : (att += 1) {
        auto_classifier.checkBudget(dl, cancel_flag) catch |e| return auto_classifier.constructionFailure(e);
        debug_trace.logf("permission", "event=auto_review_send attempt={d} target_call_id={s}", .{ att, request.review_turn.target_call_id });
        const ms = io_mod.milliTimestamp();
        const obs = if (request.review_turn.observer) |o| o.beginModelWithSchemas(.{ .model = self.model, .instructions = &.{.{ .role = .system, .content = cold_blob.auto_review_policy.get(), .cache_breakpoint = true }}, .messages = mb[0..if (self.require_caution_proof) 1 else 2], .tool_choice = .required, .provider_options = .{} }, .permission_review, request.review_turn.target_call_id, a_st.allocator().print("[{s}]", .{model_tool_schema.builtinFunctionSchemaJsonAlloc(a_st.allocator(), auto_classifier.function_schema) catch |e| return auto_classifier.constructionFailure(e)}) catch |e| return auto_classifier.constructionFailure(e)) else null;
        var res = transport.send(alloc, self.model, pay, dl, if (att > 1) (request.review_turn.review_cancel_flag orelse cancel_flag) else cancel_flag) catch |e| {
            if (obs) |c| c.emit(.{ .model_end = .{ .id = c.id, .error_name = @errorName(e), .cancelled = e == error.Cancelled } });
            if (e == error.OutOfMemory or e == error.Cancelled) return if (e == error.Cancelled and att > 1 and !cancel_flag.load(.seq_cst)) .{ .invalid = .transport_permanent } else e;
            (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(att, .call_failed, ms, "", .{ .kind = .rejected, .error_name = @errorName(e) });
            return .{ .invalid = .transport_call_failed };
        };
        if (obs) |c| c.emit(.{ .model_end = if (res == .completion) .{ .id = c.id, .completion = res.completion.completion, .cancelled = cancel_flag.load(.seq_cst) } else if (res == .failed) .{ .id = c.id, .error_name = if (res.failed.error_name.len > 0) res.failed.error_name else @tagName(res.failed.kind) } else .{ .id = c.id, .error_name = "cancelled", .cancelled = true } });
        if (res != .completion) {
            (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(att, if (res == .cancelled) .cancelled else if (res.failed.kind == .timed_out) .timed_out else if (res.failed.temporary()) .transient_failure else .permanent_failure, ms, "", if (res == .failed) res.failed else null);
            if (res == .cancelled) return if (att > 1 and !cancel_flag.load(.seq_cst)) .{ .invalid = .transport_permanent } else error.Cancelled else if (retries.plan.failed(res.failed, auto_classifier.retryNowMs()) == .stop) {
                debug_trace.logf("permission", "event=auto_review_transport_stop kind={s} error={s} http_status={d} sends={d} target_call_id={s}", .{ @tagName(res.failed.kind), res.failed.error_name, res.failed.http_status, att, request.review_turn.target_call_id });
                return .{ .invalid = if (res.failed.kind == .timed_out) .transport_timed_out else if (res.failed.temporary()) .transport_transient else .transport_permanent };
            }
            debug_trace.logf("permission", "event=auto_review_transport_retry kind={s} error={s} http_status={d} next_try={?d} target_call_id={s}", .{ @tagName(res.failed.kind), res.failed.error_name, res.failed.http_status, retries.plan.nextTry(), request.review_turn.target_call_id });
            retries.wait(request.review_turn.review_cancel_flag orelse cancel_flag) catch |e| return if (e == error.Cancelled and !cancel_flag.load(.seq_cst)) .{ .invalid = .transport_permanent } else e;
            dl = auto_classifier.reviewAttemptDeadline(self.nextAttemptTimeoutMs(&retries, att));
            continue;
        }
        defer res.completion.deinit(alloc);
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (retries.plan.budget_ms != null) auto_classifier.checkBudget(if (retries.overall_deadline.raw.nanoseconds > dl.raw.nanoseconds) retries.overall_deadline else dl, cancel_flag) catch |e| return auto_classifier.constructionFailure(e);
        const p = try parseDecision(alloc, res.completion.completion);
        (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(att, if (p == .invalid and p.invalid.is_malformed_completion()) .malformed else .answered, ms, if (res.completion.completion.tool_calls.len > 0) res.completion.completion.tool_calls[0].arguments_json else res.completion.completion.content orelse "", null);
        return if (p == .valid) .{ .valid = .{ .risk = if (p.valid.decision == .clear) .low else .high, .decision = p.valid.decision, .rationale = p.valid.rationale } } else .{ .invalid = p.invalid };
    }
}
const auto_review_fuzz_buffer_bytes = 4096;

test "auto_review classifies, matches, formats, and parses or refuses fuzzed bytes cleanly" {
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [auto_review_fuzz_buffer_bytes]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            const mid = raw.len / 2;
            const a = raw[0..mid];
            const b = raw[mid..];
            _ = classifyShell("/tmp/fx-test/w", "/tmp/fx-test/w", raw);
            _ = prohibitionMatchesAction(a, b, "shell", raw, &.{a});
            const payload = try formatReviewPayload(alloc, .{ .tool = "shell", .cmd = raw, .cwd = "/tmp/fx-test/w", .ws = "/tmp/fx-test/w", .origin = if (raw.len % 2 == 0) "root" else "subagent" }, &.{ a, b }, a, b, &.{.{ .path = a, .content = b }});
            defer alloc.free(payload);
            try std.testing.expect(payload.len > 0 and std.mem.findAny(u8, payload, "<>&") == null);
            const out = try parseDecision(alloc, .{ .finish_reason = .tool_calls, .tool_calls = &.{.{ .id = "f", .name = auto_classifier.tool_name, .arguments_json = raw }} });
            if (out == .valid) {
                defer alloc.free(out.valid.rationale);
                try std.testing.expect(out.valid.rationale.len <= 160 and text_utils.isTerminalSafe(out.valid.rationale));
            }
        }
    };
    try std.testing.fuzz({}, Runner.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "", "{\"decision\":\"clear\",\"rationale\":\"ok\"}", "{\"decision\":\"caution\",\"rationale\":\"\\u001b[31mhold\\u001b[0m\"}", "echo hi > out.txt; git status" }) ++ @import("fuzz_corpus").auto_review_v4.*) });
}

test "every saved input of the auto_review_v4 fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").auto_review_v4, auto_review_fuzz_buffer_bytes);
}
