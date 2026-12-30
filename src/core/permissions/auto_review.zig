const std = @import("std");
const auto_classifier = @import("auto_classifier.zig");
const command_admission = @import("command_admission.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const ActionInfo = struct { tool: []const u8, cmd: []const u8, cwd: []const u8, ws: []const u8, origin: []const u8 = "root", git_config_warning: ?[]const u8 = null, monitor_kind: ?[]const u8 = null, monitor_every: ?[]const u8 = null, monitor_until: ?[]const u8 = null, display_path: ?[]const u8 = null, resolved_target: ?[]const u8 = null, preimage: ?[]const u8 = null, schema_json: ?[]const u8 = null, receiver_session_id: ?[]const u8 = null, receiver_launch: ?[]const u8 = null, receiver_screen: ?[]const u8 = null, environment: ?[]const u8 = null, background: bool = false, controls_fx: bool = false, target_os: ?[]const u8 = null };
const EditedFile = struct { path: []const u8, content: []const u8 };
const PayloadMeta = struct { prior_omitted_users: usize = 0, context_incomplete: bool = false, edited_files_incomplete: bool = false, omitted_edited_files: usize = 0, verbatim: []const bool = &.{} };
pub const ParseOutcome = union(enum) { valid: struct { decision: auto_classifier.Decision, rationale: []const u8 }, invalid: auto_classifier.InvalidReason };
pub fn active() bool {
    return true;
}
fn inList(list: []const []const u8, needle: []const u8, ci: bool) bool {
    for (list) |it| if (if (ci) std.ascii.eqlIgnoreCase(it, needle) else std.mem.eql(u8, it, needle)) return true;
    return false;
}
pub fn isReadOnlyControlViewer(cmd: []const u8) bool {
    if (cmd.len == 0 or std.mem.findAny(u8, cmd, ";&<>`\\'\"(){}\n\r\x00\x0b\x0c=") != null) return false;
    var stages = std.mem.splitScalar(u8, cmd, '|');
    while (stages.next()) |st| if (!inList(&.{ "cat", "ls", "head", "tail", "wc", "stat", "file", "grep", "less", "bat", "readlink", "realpath" }, std.mem.trim(u8, st, " \t")[0 .. std.mem.findAny(u8, std.mem.trim(u8, st, " \t"), " \t") orelse std.mem.trim(u8, st, " \t").len], false)) return false;
    return true;
}
pub fn shellCallMayWrite(args_json: []const u8) bool {
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const p = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), args_json, .{}) catch return true;
    if (p != .object) return true;
    if (p.object.get("action")) |av| if (av == .string) (if (std.mem.eql(u8, av.string, "stop")) return false else if (!std.mem.eql(u8, av.string, "run")) return true) else if (av != .null) return true;
    const cmd = if (p.object.get("command")) |cv| (if (cv == .string and cv.string.len > 0) cv.string else return true) else return true;
    if (isReadOnlyControlViewer(cmd)) return false;
    if (std.mem.findAny(u8, cmd, ";&|<>`\\'\"(){}$\n\r\x00\x0b\x0c=") != null) return true;
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    const t0 = it.next() orelse "";
    return if (it.next()) |t1| !((std.mem.eql(u8, t0, "git") and inList(&.{ "push", "fetch" }, t1, false)) or (std.mem.eql(u8, t0, "npm") and std.mem.eql(u8, t1, "publish"))) else true;
}
pub fn callMayMutate(name: []const u8, args_json: []const u8) bool {
    return if (inList(&.{ "shell", "run_command" }, name, false)) shellCallMayWrite(args_json) else !inList(&.{ "read_file", "glob_files", "grep_files", "list_files", "ask_user_question", "web_search", "web_fetch", "exa_search", "read_tool_result", "read_prior_result" }, name, false);
}
fn sharesToken(line: []const u8, text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !std.ascii.isAlphanumeric(text[i])) i += 1;
        const st = i;
        while (i < text.len and std.ascii.isAlphanumeric(text[i])) i += 1;
        if ((i - st >= 4 or inList(&.{ "rm", "git", "npm", "env", "ssh", "cat", "add", "run", "mcp", "key", "tag", "put", "del", "src", "ls", "wc", "cp", "mv", "ln", "sh", "cd" }, text[st..i], true)) and @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, text[st..i])) return true;
    }
    return false;
}
pub fn prohibitionMatchesAction(global_agents: ?[]const u8, project_agents: ?[]const u8, tool: []const u8, cmd: []const u8, targets: []const []const u8) bool {
    for ([2]?[]const u8{ global_agents, project_agents }) |src| {
        var lines = std.mem.splitScalar(u8, src orelse continue, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, " \t\r"), "-*#.> \t0123456789");
            var hit = line.len > 0 and @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "block");
            for ([_][]const u8{ "never", "do not", "don't", "forbid", "forbidden", "must not", "mustn't", "prohibit", "disallow", "avoid", "without", "always ask", "only if", "only when", "unless", "not allowed", "cannot", "can't" }) |p| hit = hit or (line.len > 0 and @import("../shared/ascii_case.zig").containsIgnoreCase(line, p));
            if (!hit) continue;
            if (sharesToken(line, cmd) or sharesToken(line, tool) or (std.mem.eql(u8, tool, "read_file") and @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "read")) or (std.mem.eql(u8, tool, "edit_file") and @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "edit")) or (std.mem.eql(u8, tool, "write_file") and @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "write")) or (inList(&.{ "edit_file", "write_file" }, tool, false) and (@import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "modify") or @import("../shared/ascii_case.zig").hasWordIgnoreCase(line, "delete")))) return true;
            for (targets) |tg| if (sharesToken(line, tg) or ((inList(&.{ "edit_file", "write_file", "read_file" }, tool, false)) and (((std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(tg), ".env") or @import("../shared/ascii_case.zig").containsIgnoreCase(std.Io.Dir.path.basename(tg), ".env.")) and @import("../shared/ascii_case.zig").containsIgnoreCase(line, ".env")) or (std.Io.Dir.path.basename(tg).len > 5 and std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(tg)[std.Io.Dir.path.basename(tg).len - 5 ..], ".lock") and @import("../shared/ascii_case.zig").containsIgnoreCase(line, ".lock"))))) return true;
        }
    }
    return false;
}
fn findPendingBoundary(messages: []const types.ChatMessage, target_call_id: []const u8) ?usize {
    var i = if (target_call_id.len > 0) messages.len else 0;
    while (i > 0) : (i -= 1) if (messages[i - 1].role == .assistant) for (messages[i - 1].tool_calls) |c| if (std.mem.eql(u8, c.id, target_call_id)) return i - 1;
    return null;
}
fn unwrapToolbox(alloc: std.mem.Allocator, args_json: []const u8) std.mem.Allocator.Error!union(enum) { call: struct { name: []const u8, args: []const u8 }, readonly, unknown } {
    if (@import("../shared/json_depth.zig").exceeds(args_json)) return .unknown;
    const p = std.json.parseFromSliceLeaky(std.json.Value, alloc, args_json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unknown;
    const rv = if (p == .object) p.object.get("run") orelse return if (p.object.get("open") != null or p.object.get("search") != null) .readonly else .unknown else return .unknown;
    if (p.object.get("open") != null or p.object.get("search") != null) return if (rv == .null) .readonly else .unknown else if (rv != .string or std.mem.trim(u8, rv.string, " \t\r\n").len == 0) return .unknown;
    const av = p.object.get("arguments") orelse std.json.Value.null;
    const args: []const u8 = if (av == .string) av.string else if (av == .null) "{}" else if (av == .object) blk: {
        var w: std.Io.Writer.Allocating = .init(alloc);
        text_utils.writeJsonCompact(av, &w.writer) catch return error.OutOfMemory;
        break :blk w.written();
    } else return .unknown;
    return .{ .call = .{ .name = std.mem.trim(u8, rv.string, " \t\r\n"), .args = args } };
}
fn recordWriteCall(c: types.ToolCall, ok: bool, ta: std.mem.Allocator, out: ?*std.ArrayList(types.ToolCall), uninspected: ?*bool) std.mem.Allocator.Error!bool {
    const un = if (@import("../tooling/toolbox.zig").isCall(c.name)) try unwrapToolbox(ta, c.arguments_json) else null;
    if (un != null and un.? == .unknown and uninspected != null) uninspected.?.* = true;
    if (un != null and un.? != .call) return un.? == .unknown;
    const eff: struct { name: []const u8, args: []const u8 } = if (un) |u| .{ .name = u.call.name, .args = u.call.args } else .{ .name = c.name, .args = c.arguments_json };
    const is_file = inList(&.{ "edit_file", "write_file" }, eff.name, false);
    if ((is_file and !ok) or !callMayMutate(eff.name, eff.args)) return false;
    if ((is_file or inList(&.{ "shell", "run_command" }, eff.name, false)) and ok) (if (out) |l| try l.append(ta, .{ .id = c.id, .name = eff.name, .arguments_json = eff.args })) else if (uninspected) |u| u.* = true;
    return true;
}
pub fn scanWrites(history: []const types.HistoryTurn, within: []const types.ChatMessage, pending_id: []const u8, ta: std.mem.Allocator, out: ?*std.ArrayList(types.ToolCall), uninspected: ?*bool) std.mem.Allocator.Error!bool {
    for (history) |turn| if (turn == .compacted_summary) (if (out == null) return true else continue) else for (if (turn == .assistant) turn.assistant.execution.tool_steps else turn.interrupted.execution.tool_steps) |step| for (step.tool_calls) |c| if (c.argument_integrity == .valid and c.id.len > 0) for (step.tool_results) |r| if (r.permission_feedback.len == 0 and !r.review_feedback and std.mem.eql(u8, r.tool_call_id, c.id)) {
        if (try recordWriteCall(c, r.status == .success, ta, out, uninspected) and out == null) return true;
        break;
    };
    const b = findPendingBoundary(within, pending_id) orelse return out == null;
    for (0..b + 1) |mi| if (within[mi].role == .assistant) for (within[mi].tool_calls) |c| {
        if (mi == b and std.mem.eql(u8, c.id, pending_id)) break;
        if (c.argument_integrity == .valid and c.id.len > 0) for (if (mi < b) within[0..b] else within[b + 1 ..]) |m| if (m.role == .tool and !m.permission_feedback and !(m.tool_result_memory != null and m.tool_result_memory.?.review_feedback) and std.mem.eql(u8, m.tool_call_id orelse "", c.id)) {
            if (try recordWriteCall(c, m.tool_result_status == .success, ta, out, uninspected) and out == null) return true;
            break;
        };
    };
    return false;
}
pub fn hasAnyDirtyWrite(history: []const types.HistoryTurn, within_turn_msgs: []const types.ChatMessage, pending_call_id: []const u8) bool {
    var buf: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return scanWrites(history, within_turn_msgs, pending_call_id, fba.allocator(), null, null) catch true;
}
pub fn collectDirtyWrites(alloc: std.mem.Allocator, history: []const types.HistoryTurn, within_turn_msgs: []const types.ChatMessage, pending_call_id: []const u8, cmd: []const u8) std.mem.Allocator.Error!struct { files: []EditedFile, omitted: usize = 0, incomplete: bool = false } {
    var tmp = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&tmp);
    var c: struct { calls: std.ArrayList(types.ToolCall) = .empty, list: std.ArrayList(struct { path: []const u8, content: []const u8, seq: usize, rel: bool }) = .empty, un: bool = false } = .{};
    _ = try scanWrites(history, within_turn_msgs, pending_call_id, tmp.allocator(), &c.calls, &c.un);
    for (c.calls.items, 1..) |call, seq| {
        const is_sh = inList(&.{ "shell", "run_command" }, call.name, false);
        const p = std.json.parseFromSliceLeaky(std.json.Value, tmp.allocator(), call.arguments_json, .{}) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else std.json.Value.null;
        const path_str: ?[]const u8 = if (p != .object) null else if (is_sh) try fmt_rt.allocPrint(tmp.allocator(), "shell:{d}", .{seq}) else if (p.object.get("path")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else null) else null;
        const text: ?[]const u8 = if (p != .object) null else if (p.object.get(if (is_sh) "command" else if (std.mem.eql(u8, call.name, "edit_file")) "new_string" else "content")) |cv| (if (cv == .string) cv.string else null) else null;
        c.un = c.un or path_str == null or text == null;
        if (path_str == null or text == null) continue;
        const rel = cmd.len > 0 and std.Io.Dir.path.basename(path_str.?).len > 0 and std.mem.find(u8, cmd, std.Io.Dir.path.basename(path_str.?)) != null;
        for (c.list.items) |*it| if (std.mem.eql(u8, it.path, path_str.?)) {
            it.* = .{ .path = path_str.?, .content = text.?, .seq = seq, .rel = rel };
            break;
        } else {} else try c.list.append(tmp.allocator(), .{ .path = path_str.?, .content = text.?, .seq = seq, .rel = rel });
    }
    var s: struct { out: [8]EditedFile = undefined, n: usize = 0, rem: usize = 8192, trunc: bool = false } = .{};
    errdefer for (s.out[0..s.n]) |f| alloc.free(f.path);
    errdefer for (s.out[0..s.n]) |f| alloc.free(f.content);
    while (s.n < @min(c.list.items.len, 8) and s.rem > 0) : (s.n += 1) {
        var best = s.n;
        for (s.n + 1..c.list.items.len) |j| best = if (if (c.list.items[j].rel != c.list.items[best].rel) c.list.items[j].rel else c.list.items[j].seq > c.list.items[best].seq) j else best;
        std.mem.swap(@TypeOf(c.list.items[0]), &c.list.items[s.n], &c.list.items[best]);
        const cap = @min(@as(usize, 2048), s.rem);
        s.trunc = s.trunc or c.list.items[s.n].content.len > cap;
        var buf: std.Io.Writer.Allocating = .init(tmp.allocator());
        text_utils.writeHeadTailBounded(&buf.writer, c.list.items[s.n].content, cap, " [... omitted ...] ", .down) catch return error.OutOfMemory;
        s.rem -|= buf.written().len;
        const pc = try alloc.dupe(u8, c.list.items[s.n].path);
        errdefer alloc.free(pc);
        s.out[s.n] = .{ .path = pc, .content = try alloc.dupe(u8, buf.written()) };
    }
    return .{ .files = try alloc.dupe(EditedFile, s.out[0..s.n]), .omitted = c.list.items.len -| s.n, .incomplete = c.list.items.len > s.n or s.trunc or c.un };
}
fn writeJsonKv(alloc: std.mem.Allocator, w: *std.Io.Writer, prefix: []const u8, text: []const u8, cap: usize) !void {
    try w.writeAll(prefix);
    var s: struct { buf: std.Io.Writer.Allocating, i: usize = 0 } = .{ .buf = .init(alloc) };
    defer mem_utils.deinit_writer_allocating(&s.buf);
    if (cap > 0 and text.len > cap) try text_utils.writeHeadTailBounded(&s.buf.writer, text, cap, " [... omitted ...] ", .down);
    const out = if (cap > 0 and text.len > cap) s.buf.written() else text;
    try w.writeByte('"');
    while (s.i < out.len) : (s.i += 1) {
        if (@as(?[]const u8, if (out[s.i] == '"') "\\\"" else if (out[s.i] == '\\') "\\\\" else if (out[s.i] == '\n') "\\n" else if (out[s.i] == '\r') "\\r" else if (out[s.i] == '\t') "\\t" else if (out[s.i] == '<') "\\u003c" else if (out[s.i] == '>') "\\u003e" else if (out[s.i] == '&') "\\u0026" else null)) |e| try w.writeAll(e) else if (out[s.i] < 0x20) try w.print("\\u{x:0>4}", .{out[s.i]}) else if (out[s.i] == 0xe2 and s.i + 2 < out.len and out[s.i + 1] == 0x80 and (out[s.i + 2] == 0xa8 or out[s.i + 2] == 0xa9)) {
            try w.writeAll(if (out[s.i + 2] == 0xa8) "\\u2028" else "\\u2029");
            s.i += 2;
        } else try w.writeByte(out[s.i]);
    }
    try w.writeByte('"');
}
pub fn formatReviewPayload(alloc: std.mem.Allocator, action: ActionInfo, user_msgs: []const []const u8, global_agents: ?[]const u8, project_agents: ?[]const u8, edited_files: []const EditedFile, meta: PayloadMeta) !?[]u8 {
    if ((if (global_agents) |g| g.len else 0) +| (if (project_agents) |p| p.len else 0) > 32 * 1024) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "{\"action\":{\"tool\":", action.tool }, .{ ",\"cmd\":", action.cmd }, .{ ",\"cwd\":", action.cwd }, .{ ",\"ws\":", action.ws }, .{ ",\"origin\":", if (action.origin.len > 0 and !std.mem.eql(u8, action.origin, "root")) action.origin else null }, .{ ",\"git_config_warning\":", action.git_config_warning }, .{ ",\"monitor_kind\":", action.monitor_kind }, .{ ",\"monitor_every\":", action.monitor_every }, .{ ",\"monitor_until\":", action.monitor_until }, .{ ",\"display_path\":", action.display_path }, .{ ",\"resolved_target\":", action.resolved_target }, .{ ",\"preimage\":", action.preimage }, .{ ",\"schema_json\":", action.schema_json }, .{ ",\"receiver_session_id\":", action.receiver_session_id }, .{ ",\"receiver_launch\":", action.receiver_launch }, .{ ",\"receiver_screen\":", action.receiver_screen }, .{ ",\"environment\":", action.environment }, .{ ",\"target_os\":", action.target_os } }, 0..) |f, fi| if (f[1]) |v| if (fi < 4 or v.len > 0) try writeJsonKv(alloc, &out.writer, f[0], v, 0);
    for ([2]struct { bool, []const u8 }{ .{ action.background, ",\"background\":true" }, .{ action.controls_fx, ",\"controls_fx\":true" } }) |f| if (f[0]) try out.writer.writeAll(f[1]);
    try out.writer.writeByte('}');
    if (out.written().len - "{\"action\":".len > auto_classifier.max_review_evidence_bytes) return null;
    try out.writer.writeAll(",\"user_messages\":[");
    const caps = try alloc.alloc(?usize, user_msgs.len);
    defer alloc.free(caps);
    for (user_msgs, caps, 0..) |msg, *c, i| c.* = if (i < meta.verbatim.len and meta.verbatim[i]) msg.len else null;
    var st: struct { omitted: usize = 0, older_cut: bool = false, rem: usize = 16 * 1024, ef_inc: bool } = .{ .ef_inc = meta.edited_files_incomplete or meta.omitted_edited_files > 0 };
    if (std.mem.findScalar(?usize, caps, null)) |fp| {
        const lp = std.mem.findScalarLast(?usize, caps, null).?;
        if (fp != lp) {
            caps[fp] = @min(user_msgs[fp].len, 4 * 1024);
            st.older_cut = caps[fp].? < user_msgs[fp].len;
            st.rem -|= caps[fp].?;
        }
        if (user_msgs[lp].len > @min(@as(usize, 8 * 1024), st.rem)) return null;
        caps[lp] = user_msgs[lp].len;
        st.rem -|= user_msgs[lp].len;
        var i = lp;
        while (i > fp) : (i -= 1) if (caps[i - 1] == null) {
            if (user_msgs[i - 1].len <= st.rem or st.rem >= " [... omitted ...] ".len + 4) {
                caps[i - 1] = @min(user_msgs[i - 1].len, st.rem);
                st.older_cut = st.older_cut or caps[i - 1].? < user_msgs[i - 1].len;
                st.rem -|= caps[i - 1].?;
            } else st.omitted += 1;
        };
    }
    for (user_msgs, caps, 0..) |msg, maybe_cap, idx| if (maybe_cap) |cap| {
        try fmt_rt.print(&out.writer, "{s}{{\"seq\":{d}", .{ if (out.written()[out.written().len - 1] != '[') "," else "", idx + 1 });
        try writeJsonKv(alloc, &out.writer, ",\"text\":", msg, if (cap < msg.len) cap else 0);
        try out.writer.writeByte('}');
    };
    try out.writer.writeByte(']');
    if (st.omitted +| meta.prior_omitted_users > 0) try fmt_rt.print(&out.writer, ",\"omitted_user_turns\":{d}", .{st.omitted +| meta.prior_omitted_users});
    if (meta.context_incomplete or st.older_cut or st.omitted +| meta.prior_omitted_users > 0) try out.writer.writeAll(",\"context_incomplete\":true");
    for ([_]struct { []const u8, ?[]const u8 }{ .{ ",\"global_agents_md\":", global_agents }, .{ ",\"project_agents_md\":", project_agents } }) |p| if (p[1]) |txt| if (txt.len > 0) try writeJsonKv(alloc, &out.writer, p[0], txt, 0);
    for (edited_files, 0..) |f, fi| {
        st.ef_inc = st.ef_inc or f.content.len > 2048;
        try writeJsonKv(alloc, &out.writer, if (fi == 0) ",\"edited_files_untrusted\":[{\"path\":" else ",{\"path\":", f.path, 0);
        try writeJsonKv(alloc, &out.writer, ",\"content\":", f.content, if (f.content.len > 2048) 2048 else 0);
        try out.writer.writeAll(if (fi + 1 == edited_files.len) "}]" else "}");
    }
    if (st.ef_inc) try out.writer.writeAll(",\"edited_files_incomplete\":true");
    if (meta.omitted_edited_files > 0) try fmt_rt.print(&out.writer, ",\"omitted_edited_files\":{d}", .{meta.omitted_edited_files});
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}
pub fn sanitizeRationale(alloc: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    var s: struct { clean: std.ArrayList(u8) = .empty, i: usize = 0 } = .{};
    defer s.clean.deinit(alloc);
    while (s.i < raw.len) : (s.i += 1) if (raw[s.i] == 0x1b) {
        const k = if (s.i + 1 < raw.len) raw[s.i + 1] else 0;
        s.i += @intFromBool(s.i + 1 < raw.len);
        if (k == '[') while (s.i + 1 < raw.len and (raw[s.i + 1] < 0x40 or raw[s.i + 1] > 0x7e)) : (s.i += 1) {} else if (k == ']') while (s.i + 1 < raw.len and raw[s.i + 1] != 0x07 and !(raw[s.i + 1] == 0x1b and s.i + 2 < raw.len and raw[s.i + 2] == '\\')) : (s.i += 1) {};
        if (k == '[' or k == ']') s.i += if (k == ']' and s.i + 1 < raw.len and raw[s.i + 1] == 0x1b) @as(usize, 2) else @intFromBool(s.i + 1 < raw.len);
    } else if (raw[s.i] != 0x7f and (raw[s.i] >= 0x20 or std.ascii.isWhitespace(raw[s.i]))) try s.clean.append(alloc, raw[s.i]);
    const full = (try text_utils.encodeTerminalSafeInline(alloc, s.clean.items, s.clean.items.len *| 6 +| 16)).bytes;
    for ([_][]const u8{ "review_caution", "tool_review_held", "auto_review", "permission_decision", "edited_files_untrusted", "user_messages", "global_agents_md", "project_agents_md", "review_unavailable", "reversible_exec", "needs_review" }) |tok| if ((full.len > 0 and (full[0] == '{' or full[0] == '[')) or @import("../shared/ascii_case.zig").containsIgnoreCase(full, tok)) {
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
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, completion.tool_calls[0].arguments_json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{ .invalid = .arguments_json };
    defer mem_utils.deinitParsed(parsed);
    return if (parsed.value == .object and parsed.value.object.count() == 2) (if (parsed.value.object.get("decision")) |dv| (if (dv == .string and (std.mem.eql(u8, dv.string, "clear") or std.mem.eql(u8, dv.string, "caution"))) (if (parsed.value.object.get("rationale")) |rv| (if (rv == .string and std.mem.trim(u8, rv.string, " \t\r\n").len > 0) .{ .valid = .{ .decision = if (dv.string[1] == 'l') .clear else .caution, .rationale = try sanitizeRationale(alloc, rv.string) } } else .{ .invalid = .arguments_shape }) else .{ .invalid = .arguments_shape }) else .{ .invalid = .arguments_decision }) else .{ .invalid = .arguments_decision }) else .{ .invalid = .arguments_shape };
}
fn appendAnswerEntry(arena: std.mem.Allocator, msgs: *std.ArrayList([]const u8), verb: *std.ArrayList(bool), ans_bytes: *usize, e: auto_classifier.PriorToolResultEntry, stored: ?auto_classifier.StoredResults) std.mem.Allocator.Error!bool {
    const raw = if (e.stored_answers) |st| (if (st.bytes == 0 or ans_bytes.* +| st.bytes > auto_classifier.max_review_evidence_bytes) return false else st.inline_text orelse (stored orelse return false).read_fn((stored.?).context, arena, st.handle) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false) else if (e.user_answer) (if (ans_bytes.* +| (e.user_answer_text orelse e.content).len > auto_classifier.max_review_evidence_bytes) return false else e.user_answer_text orelse e.content) else return true;
    if (e.stored_answers) |st| if (raw.len != st.bytes) return false;
    ans_bytes.* += raw.len;
    for ((try types.answeredQuestions(arena, raw)) orelse return e.stored_answers == null) |p| if (p.answer.len > 0) {
        try msgs.append(arena, p.answer);
        try verb.append(arena, true);
    };
    return true;
}
pub fn buildPayloadForRequest(arena: std.mem.Allocator, request: auto_classifier.ReviewRequest, raw_msgs: []const types.ChatMessage, cancel_flag: ?*const std.atomic.Value(bool)) !?[]u8 {
    const max_b = auto_classifier.max_review_evidence_bytes;
    if (request.prior_tool_results.older_user_answers_omitted or request.review_turn.agents_md_incomplete or request.review_turn.workspace_root.len > max_b or !(if (request.action == .command) request.action.command.command.len <= max_b and request.action.command.resolved_cwd.len <= max_b and request.action.command.command.len +| request.action.command.resolved_cwd.len <= max_b and (if (request.action.command.git_config_warning) |w| w.len <= max_b else true) and (if (request.action.command.monitor_every) |e| e.len <= max_b else true) and (if (request.action.command.monitor_until) |u| u.len <= max_b else true) and (request.action.command.environment != .clean or request.action.command.environment.clean.len > 0) and (request.action.command.environment != .user or request.action.command.environment.user.len > 0) else if (request.action == .shell_input) request.action.shell_input.receiver != null and request.action.shell_input.arguments_json.len <= max_b and request.action.shell_input.receiver.?.cwd.len <= max_b and request.action.shell_input.receiver.?.session_id.len <= max_b and request.action.shell_input.receiver.?.launch_command.len <= max_b and request.action.shell_input.receiver.?.screen.len <= max_b else if (request.action == .tool) request.action.tool.tool_name.len <= max_b and request.action.tool.arguments_json.len <= max_b and (if (request.action.tool.schema_json) |s| s.len <= max_b else !request.action.tool.schema_required) else request.action.file_mutation.tool_name.len <= max_b and request.action.file_mutation.display_path.len <= max_b and try auto_classifier.serializedFileReviewBytes(arena, request.action.file_mutation.review, cancel_flag) <= max_b)) return null;
    const cmd_str: []const u8 = if (request.action == .command) request.action.command.command else if (request.action == .shell_input) request.action.shell_input.arguments_json else if (request.action == .tool) request.action.tool.arguments_json else blk: {
        var b: struct { w: std.Io.Writer.Allocating, off: usize = 0 } = .{ .w = .init(arena) };
        fmt_rt.print(&b.w.writer, "{s} (+{d}/-{d})", .{ request.action.file_mutation.display_path, request.action.file_mutation.additions, request.action.file_mutation.deletions }) catch return error.OutOfMemory;
        while (b.off < request.action.file_mutation.review.rowCount()) {
            if (cancel_flag) |cf| if (cf.load(.seq_cst)) return error.Cancelled;
            var vp = try request.action.file_mutation.review.viewport(arena, b.off, 128);
            defer vp.deinit(arena);
            if (vp.lines.len == 0) break;
            for (vp.lines) |l| {
                fmt_rt.print(&b.w.writer, "\n{c}{s}", .{ @as(u8, if (l.op == .addition) '+' else if (l.op == .deletion) '-' else ' '), l.text }) catch return error.OutOfMemory;
                if (b.w.written().len > max_b) return null;
            }
            b.off += vp.lines.len;
        }
        break :blk b.w.written();
    };
    const info: ActionInfo = .{ .tool = if (request.action == .command) "shell" else if (request.action == .shell_input) "shell_input" else if (request.action == .tool) request.action.tool.tool_name else request.action.file_mutation.tool_name, .cmd = cmd_str, .cwd = if (request.action == .command) request.action.command.resolved_cwd else if (request.action == .shell_input) request.action.shell_input.receiver.?.cwd else request.review_turn.workspace_root, .ws = request.review_turn.workspace_root, .origin = @tagName(request.review_turn.origin), .git_config_warning = if (request.action == .command) request.action.command.git_config_warning else null, .monitor_kind = if (request.action == .command and request.action.command.monitor_kind != .none) @tagName(request.action.command.monitor_kind) else null, .monitor_every = if (request.action == .command and request.action.command.monitor_kind != .none) request.action.command.monitor_every else null, .monitor_until = if (request.action == .command and request.action.command.monitor_kind != .none) request.action.command.monitor_until else null, .display_path = if (request.action == .file_mutation) request.action.file_mutation.display_path else null, .resolved_target = if (request.action == .command) request.ctrl_target else null, .preimage = if (request.action == .file_mutation) @tagName(request.action.file_mutation.preimage) else null, .schema_json = if (request.action == .tool) request.action.tool.schema_json else null, .receiver_session_id = if (request.action == .shell_input) request.action.shell_input.receiver.?.session_id else null, .receiver_launch = if (request.action == .shell_input) request.action.shell_input.receiver.?.launch_command else null, .receiver_screen = if (request.action == .shell_input) request.action.shell_input.receiver.?.screen else null, .environment = if (request.action == .command) @tagName(request.action.command.environment) else null, .background = request.action == .command and request.action.command.background, .controls_fx = request.ctrl_target != null, .target_os = if (request.action == .command) command_admission.osTagName(request.action.command.target_os) else null };
    var rs: struct { msgs: std.ArrayList([]const u8) = .empty, verb: std.ArrayList(bool) = .empty, ans: usize = 0, meta: PayloadMeta } = .{ .meta = .{ .context_incomplete = request.prior_tool_results.older_entries_omitted } };
    if (request.review_turn.origin == .root) if (!(try @import("auto_classifier_context.zig").appendHistoryUserTurns(arena, &rs.msgs, request.review_turn.history, null)).complete) return null;
    if (request.review_turn.origin == .root and request.review_turn.opener_author == .user) if (request.review_turn.opener_text) |t| if (t.len > 0) try rs.msgs.append(arena, t);
    if (rs.msgs.items.len == 0 and request.review_turn.trusted_root_context.len > 0) if (@import("auto_classifier_context.zig").rootUserRequestContext(request.review_turn.trusted_root_context)) |c| {
        const pm = try @import("auto_classifier_context.zig").parseCanonicalMessages(arena, c);
        try rs.msgs.appendSlice(arena, pm.msgs);
        rs.meta.prior_omitted_users +|= pm.omitted;
        rs.meta.context_incomplete = rs.meta.context_incomplete or pm.omitted > 0;
    };
    try rs.verb.appendNTimes(arena, false, rs.msgs.items.len);
    const consumed = try arena.alloc(bool, request.prior_tool_results.entries.len);
    @memset(consumed, false);
    if (request.review_turn.origin == .root) if (findPendingBoundary(raw_msgs, request.review_turn.target_call_id)) |end| for (raw_msgs[0..end]) |m| if (@import("../agent/runtime/execution_memory.zig").userSteeringText(m)) |raw_t| {
        if (std.mem.trim(u8, raw_t, " \t\r\n").len > 0) try rs.msgs.append(arena, std.mem.trim(u8, raw_t, " \t\r\n"));
        try rs.verb.appendNTimes(arena, false, rs.msgs.items.len - rs.verb.items.len);
    } else if (m.role == .tool and !m.permission_feedback and !(m.tool_result_memory != null and m.tool_result_memory.?.review_feedback)) if (m.tool_call_id) |cid| for (request.prior_tool_results.entries, 0..) |e, ei| if (!consumed[ei] and std.mem.eql(u8, e.tool_call_id, cid)) {
        consumed[ei] = true;
        if (!try appendAnswerEntry(arena, &rs.msgs, &rs.verb, &rs.ans, e, request.stored_results)) return null;
        break;
    };
    for (request.prior_tool_results.entries, 0..) |e, ei| if (!consumed[ei] and !try appendAnswerEntry(arena, &rs.msgs, &rs.verb, &rs.ans, e, request.stored_results)) return null;
    const dirty = try collectDirtyWrites(arena, request.review_turn.history, raw_msgs, request.review_turn.target_call_id, info.cmd);
    return formatReviewPayload(arena, info, rs.msgs.items, request.review_turn.global_agents_md, request.review_turn.project_agents_md, dirty.files, .{ .prior_omitted_users = rs.meta.prior_omitted_users, .context_incomplete = rs.meta.context_incomplete, .edited_files_incomplete = dirty.incomplete, .omitted_edited_files = dirty.omitted, .verbatim = rs.verb.items }) catch return error.OutOfMemory;
}
pub fn review(self: *const auto_classifier.Reviewer, alloc: std.mem.Allocator, transport: auto_classifier.Transport, cancel_flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp, request: auto_classifier.ReviewRequest) !auto_classifier.ParseOutcome {
    const t0 = @import("../shared/io.zig").milliTimestamp();
    debug_trace.logf("permission", "event=auto_review_compose_start origin={s} view=v4 source_model={s} reviewer_model={s} pending_calls={d} trusted_root_bytes={d} target_call_id={s}", .{ @tagName(request.review_turn.origin), request.review_turn.model, self.model, request.review_turn.pending_assistant.tool_calls.len, request.review_turn.trusted_root_context.len, request.review_turn.target_call_id });
    var a_st = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&a_st);
    const out: auto_classifier.ParseOutcome = inner: {
        const uc = (if (!auto_classifier.validateReviewTurn(request.review_turn)) null else request.review_payload orelse try buildPayloadForRequest(a_st.allocator(), request, request.review_turn.current_turn_untrusted_messages, cancel_flag)) orelse {
            debug_trace.logf("permission", "event=auto_review_compose_result result={s} outcome={s} root_user_bytes={d} elapsed_ms={d} target_call_id={s}", .{ if (auto_classifier.validateReviewTurn(request.review_turn)) "evidence_incomplete" else "invalid_context", if (auto_classifier.validateReviewTurn(request.review_turn)) "evidence_incomplete" else "invalid_context", request.review_turn.trusted_root_context.len, @import("../shared/io.zig").milliTimestamp() - t0, request.review_turn.target_call_id });
            break :inner if (auto_classifier.validateReviewTurn(request.review_turn)) .evidence_incomplete else .{ .invalid = .invalid_context };
        };
        const mb = [2]types.ChatMessage{ .{ .role = .user, .content = uc }, .{ .role = .assistant, .tool_calls = if (!self.require_caution_proof) for (request.review_turn.pending_assistant.tool_calls, 0..) |c, i| {
            if (std.mem.eql(u8, c.id, request.review_turn.target_call_id)) break request.review_turn.pending_assistant.tool_calls[i .. i + 1];
        } else &.{} else &.{} } };
        const pay = transport.build_fn(transport.context, a_st.allocator(), self.model, fmt_rt.allocPrint(a_st.allocator(), "[{s}]", .{@import("../tooling/model_tool_schema.zig").builtinFunctionSchemaJsonAlloc(a_st.allocator(), auto_classifier.function_schema) catch |e| break :inner try auto_classifier.constructionFailure(e)}) catch |e| break :inner try auto_classifier.constructionFailure(e), &.{.{ .role = .system, .content = @import("../shared/cold_blob.zig").auto_review_policy.get(), .cache_breakpoint = true }}, mb[0..if (self.require_caution_proof) 1 else 2], &.{}, request.review_turn.target_call_id, deadline, cancel_flag) catch |e| break :inner try auto_classifier.constructionFailure(e);
        debug_trace.logf("permission", "event=auto_review_compose_result result=ready root_user_bytes={d} payload_bytes={d} elapsed_ms={d} target_call_id={s}", .{ request.review_turn.trusted_root_context.len, pay.len, @import("../shared/io.zig").milliTimestamp() - t0, request.review_turn.target_call_id });
        var retries = auto_classifier.Retries.init(request.review_turn.wait_status);
        defer retries.clear();
        if (@import("../shared/io.zig").getenv("FX_TEST_REVIEW_RETRY_BUDGET_MS") == null and request.review_turn.person_can_answer) retries.plan.budget_ms = null;
        var lr: struct { att: usize = 1, dl: std.Io.Clock.Timestamp } = .{ .dl = deadline };
        while (true) : (lr.att += 1) {
            auto_classifier.checkBudget(lr.dl, cancel_flag) catch |e| break :inner try auto_classifier.constructionFailure(e);
            debug_trace.logf("permission", "event=auto_review_send attempt={d} target_call_id={s}", .{ lr.att, request.review_turn.target_call_id });
            const ms = @import("../shared/io.zig").milliTimestamp();
            const obs = if (request.review_turn.observer) |o| o.beginModelWithSchemas(.{ .model = self.model, .instructions = &.{.{ .role = .system, .content = @import("../shared/cold_blob.zig").auto_review_policy.get(), .cache_breakpoint = true }}, .messages = mb[0..if (self.require_caution_proof) 1 else 2], .tool_choice = .required, .provider_options = .{} }, .permission_review, request.review_turn.target_call_id, fmt_rt.allocPrint(a_st.allocator(), "[{s}]", .{@import("../tooling/model_tool_schema.zig").builtinFunctionSchemaJsonAlloc(a_st.allocator(), auto_classifier.function_schema) catch |e| break :inner try auto_classifier.constructionFailure(e)}) catch |e| break :inner try auto_classifier.constructionFailure(e)) else null;
            var res = transport.send(alloc, self.model, pay, lr.dl, if (lr.att > 1) (request.review_turn.review_cancel_flag orelse cancel_flag) else cancel_flag) catch |e| {
                if (obs) |c| c.emit(.{ .model_end = .{ .id = c.id, .error_name = @errorName(e), .cancelled = e == error.Cancelled } });
                if (e == error.OutOfMemory or e == error.Cancelled) if (e == error.Cancelled and lr.att > 1 and !cancel_flag.load(.seq_cst)) break :inner .{ .invalid = .transport_permanent } else return e;
                (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(lr.att, .call_failed, ms, "", .{ .kind = .rejected, .error_name = @errorName(e) });
                break :inner .{ .invalid = .transport_call_failed };
            };
            if (obs) |c| c.emit(.{ .model_end = if (res == .completion) .{ .id = c.id, .completion = res.completion.completion, .cancelled = cancel_flag.load(.seq_cst) } else if (res == .failed) .{ .id = c.id, .error_name = if (res.failed.error_name.len > 0) res.failed.error_name else @tagName(res.failed.kind) } else .{ .id = c.id, .error_name = "cancelled", .cancelled = true } });
            if (res != .completion) {
                (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(lr.att, if (res == .cancelled) .cancelled else if (res.failed.kind == .timed_out) .timed_out else if (res.failed.temporary()) .transient_failure else .permanent_failure, ms, "", if (res == .failed) res.failed else null);
                if (res == .cancelled) (if (lr.att > 1 and !cancel_flag.load(.seq_cst)) break :inner .{ .invalid = .transport_permanent } else return error.Cancelled) else if (retries.plan.failed(res.failed, auto_classifier.retryNowMs()) == .stop) {
                    debug_trace.logf("permission", "event=auto_review_transport_stop kind={s} error={s} http_status={d} sends={d} target_call_id={s}", .{ @tagName(res.failed.kind), res.failed.error_name, res.failed.http_status, lr.att, request.review_turn.target_call_id });
                    break :inner .{ .invalid = if (res.failed.kind == .timed_out) .transport_timed_out else if (res.failed.temporary()) .transport_transient else .transport_permanent };
                }
                debug_trace.logf("permission", "event=auto_review_transport_retry kind={s} error={s} http_status={d} next_try={?d} target_call_id={s}", .{ @tagName(res.failed.kind), res.failed.error_name, res.failed.http_status, retries.plan.nextTry(), request.review_turn.target_call_id });
                retries.wait(request.review_turn.review_cancel_flag orelse cancel_flag) catch |e| if (e == error.Cancelled and !cancel_flag.load(.seq_cst)) break :inner .{ .invalid = .transport_permanent } else return e;
                lr.dl = auto_classifier.reviewAttemptDeadline(self.nextAttemptTimeoutMs(&retries, lr.att));
                continue;
            }
            defer res.completion.deinit(alloc);
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            if (retries.plan.budget_ms != null) auto_classifier.checkBudget(if (retries.overall_deadline.raw.nanoseconds > lr.dl.raw.nanoseconds) retries.overall_deadline else lr.dl, cancel_flag) catch |e| break :inner try auto_classifier.constructionFailure(e);
            const p = try parseDecision(alloc, res.completion.completion);
            (auto_classifier.SendReport{ .log = request.attempt_log, .review = "first", .target_call_id = request.review_turn.target_call_id, .model = self.model, .payload = pay }).finish(lr.att, if (p == .invalid and p.invalid.is_malformed_completion()) .malformed else .answered, ms, if (res.completion.completion.tool_calls.len > 0) res.completion.completion.tool_calls[0].arguments_json else res.completion.completion.content orelse "", null);
            break :inner if (p == .valid) .{ .valid = .{ .risk = if (p.valid.decision == .clear) .low else .high, .decision = p.valid.decision, .rationale = p.valid.rationale } } else .{ .invalid = p.invalid };
        }
    };
    debug_trace.logf("permission", "event=auto_v4_result call_id={s} verdict={s} dirty={d}", .{ request.review_turn.target_call_id, if (out == .valid) @tagName(out.valid.decision) else "unavailable", @intFromBool(request.dirty_write) });
    return out;
}
test "auto_review classifies, matches, formats, and parses or refuses fuzzed bytes cleanly" {
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [4096]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            const mid = raw.len / 2;
            const a = raw[0..mid];
            const b = raw[mid..];
            _ = isReadOnlyControlViewer(raw);
            _ = shellCallMayWrite(raw);
            _ = callMayMutate("toolbox", raw);
            _ = prohibitionMatchesAction(a, b, "shell", raw, &.{a});
            if (try formatReviewPayload(alloc, .{ .tool = "shell", .cmd = raw, .cwd = "/tmp/fx-test/w", .ws = "/tmp/fx-test/w", .origin = if (raw.len % 2 == 0) "root" else "subagent", .controls_fx = raw.len % 2 == 1, .resolved_target = if (raw.len % 3 == 0) a else null }, &.{ a, b }, a, b, &.{.{ .path = a, .content = b }}, .{ .verbatim = &.{ raw.len % 5 == 0, raw.len % 7 == 0 } })) |payload| {
                defer alloc.free(payload);
                try std.testing.expect(payload.len > 0 and std.mem.findAny(u8, payload, "<>&") == null);
            }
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
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").auto_review_v4, 4096);
}
