//! Unit tests for `auto_review.zig` and `review_retry.zig` v4 semantics.

const std = @import("std");
const auto_classifier = @import("auto_classifier.zig");
const auto_review = @import("auto_review.zig");
const review_retry = @import("review_retry.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const mem = std.mem;
const testing = std.testing;
const ws = "/tmp/fx-test/w";

test "auto_review classifyShell table and shellWritesFile" {
    const cases = [_]struct { cmd: []const u8, want: auto_review.ShellClass, writes: bool }{
        .{ .cmd = "mkdir -p out", .want = .needs_review, .writes = true },
        .{ .cmd = "git add .", .want = .reversible_no_exec, .writes = false },
        .{ .cmd = "git commit -m ok", .want = .reversible_exec, .writes = false },
        .{ .cmd = "git stash push", .want = .reversible_no_exec, .writes = false },
        .{ .cmd = "rm -rf /tmp/fx-test/w/build-tmp", .want = .reversible_no_exec, .writes = false },
        .{ .cmd = "echo hi", .want = .reversible_no_exec, .writes = false },
        .{ .cmd = "echo hi > out.txt", .want = .needs_review, .writes = true },
        .{ .cmd = "echo hi >> out.txt", .want = .needs_review, .writes = true },
        .{ .cmd = "tee out.txt", .want = .needs_review, .writes = true },
        .{ .cmd = "cp a b", .want = .needs_review, .writes = true },
        .{ .cmd = "mv a b", .want = .needs_review, .writes = true },
        .{ .cmd = "install a b", .want = .needs_review, .writes = true },
        .{ .cmd = "chmod +x run.sh", .want = .needs_review, .writes = true },
        .{ .cmd = "ln -s a b", .want = .needs_review, .writes = true },
        .{ .cmd = "sed -i s/a/b/ f", .want = .needs_review, .writes = true },
        .{ .cmd = "perl -pi -e s/a/b/ f", .want = .needs_review, .writes = true },
        .{ .cmd = "sh ./scripts/check.sh", .want = .reversible_exec, .writes = false },
        .{ .cmd = "npm test", .want = .reversible_exec, .writes = false },
        .{ .cmd = "zig build", .want = .reversible_exec, .writes = false },
        .{ .cmd = "make", .want = .reversible_exec, .writes = false },
        .{ .cmd = "pytest", .want = .reversible_exec, .writes = false },
        .{ .cmd = "rm -rf /tmp/fx-test/w/src", .want = .needs_review, .writes = false },
        .{ .cmd = "rm -rf /tmp/fx-test/w", .want = .needs_review, .writes = false },
        .{ .cmd = "git push origin main", .want = .needs_review, .writes = false },
        .{ .cmd = "npm install foo", .want = .needs_review, .writes = false },
        .{ .cmd = "curl https://x.invalid", .want = .needs_review, .writes = false },
        .{ .cmd = "sh -c \"ls\"", .want = .needs_review, .writes = true },
        .{ .cmd = "python3 -c \"print(1)\"", .want = .needs_review, .writes = true },
        .{ .cmd = "node -e \"1\"", .want = .needs_review, .writes = true },
        .{ .cmd = "ruby -e \"1\"", .want = .needs_review, .writes = true },
        .{ .cmd = "tee ''/etc/passwd", .want = .needs_review, .writes = true },
        .{ .cmd = "cat \"AG\"ENTS.md", .want = .needs_review, .writes = false },
        .{ .cmd = "echo a>/etc/passwd</dev/null", .want = .needs_review, .writes = true },
        .{ .cmd = "echo x > .git/hooks/pre-commit", .want = .needs_review, .writes = true },
        .{ .cmd = "cp a .husky/pre-push", .want = .needs_review, .writes = true },
        .{ .cmd = "mv a .envrc", .want = .needs_review, .writes = true },
        .{ .cmd = "chmod +x .git/hooks/pre-commit", .want = .needs_review, .writes = true },
        .{ .cmd = "cat .git/hooks/pre-commit", .want = .needs_review, .writes = false },
        .{ .cmd = "cat .husky/pre-push", .want = .needs_review, .writes = false },
        .{ .cmd = "cat .envrc", .want = .needs_review, .writes = false },
        .{ .cmd = "BASH_ENV=x ls", .want = .needs_review, .writes = false },
        .{ .cmd = "LD_PRELOAD=/tmp/fx-test/w/x.so ls", .want = .needs_review, .writes = false },
        .{ .cmd = "git checkout -- .", .want = .needs_review, .writes = false },
        .{ .cmd = "git tag --delete v1", .want = .needs_review, .writes = false },
        .{ .cmd = "git branch --force a b", .want = .needs_review, .writes = false },
        .{ .cmd = "git -c x=y status", .want = .needs_review, .writes = false },
        .{ .cmd = "git stash drop", .want = .needs_review, .writes = false },
        .{ .cmd = "dd if=a of=b", .want = .needs_review, .writes = true },
        .{ .cmd = "mkfs.ext4 img", .want = .needs_review, .writes = false },
        .{ .cmd = "cat < in.txt", .want = .needs_review, .writes = false },
    };
    for (cases) |c| {
        errdefer std.debug.print("classifyShell failed for: {s}\n", .{c.cmd});
        try testing.expectEqual(c.want, auto_review.classifyShell(ws, ws, c.cmd));
        try testing.expectEqual(c.writes, auto_review.shellWritesFile(c.cmd));
    }
    try testing.expect(auto_review.isPathInWorkspace(ws, ws ++ "/a"));
    try testing.expect(!auto_review.isPathInWorkspace(ws, ws ++ "2"));
    try testing.expect(auto_review.commandStaysInWorkspace(ws, ws, "ls src"));
    try testing.expect(!auto_review.commandStaysInWorkspace(ws, ws, "cat /etc/passwd"));
}

test "auto_review prohibitionMatchesAction table" {
    const g_all = "never read .env\nnever run rm*\nNever install packages";
    const p_all = "never edit *.lock\nNever push to main";
    const cases = [_]struct { g: ?[]const u8 = null, p: ?[]const u8 = null, tool: []const u8, cmd: []const u8 = "", tgs: []const []const u8 = &.{}, want: bool }{
        .{ .g = "never read .env", .tool = "read_file", .tgs = &.{"/tmp/fx-test/w/.env"}, .want = true },
        .{ .p = "never edit *.lock", .tool = "edit_file", .tgs = &.{"/tmp/fx-test/w/deps.lock"}, .want = true },
        .{ .g = "never run rm*", .tool = "shell", .cmd = "rm -rf tmp", .want = true },
        .{ .p = "Never push to main", .tool = "shell", .cmd = "git push", .want = true },
        .{ .g = "Never install packages", .tool = "shell", .cmd = "npm install x", .want = true },
        .{ .g = g_all, .p = p_all, .tool = "shell", .cmd = "ls", .want = false },
    };
    for (cases) |c| try testing.expectEqual(c.want, auto_review.prohibitionMatchesAction(c.g, c.p, c.tool, c.cmd, c.tgs));
}

test "auto_review dirtyWrites table" {
    const alloc = testing.allocator;
    const ok_edit: types.ToolCall = .{ .id = "e1", .name = "edit_file", .arguments_json = "{\"path\":\"a.sh\",\"new_string\":\"echo 2\"}" };
    const ok_write: types.ToolCall = .{ .id = "w1", .name = "write_file", .arguments_json = "{\"path\":\"b.sh\",\"content\":\"echo 1\"}" };
    const pending: types.ToolCall = .{ .id = "p1", .name = "shell", .arguments_json = "{\"command\":\"sh b.sh\"}" };
    const later: types.ToolCall = .{ .id = "l1", .name = "write_file", .arguments_json = "{\"path\":\"c.sh\",\"content\":\"echo 3\"}" };
    const rev_mem: types.ToolResultMemory = .{ .review_feedback = true };
    const sh = struct {
        fn call(id: []const u8, cmd: []const u8) types.ToolCall {
            return .{ .id = id, .name = "shell", .arguments_json = cmd };
        }
    }.call;
    const cases = [_]struct {
        label: []const u8,
        hk: enum { none, assistant, interrupted } = .none,
        wp: enum { none, prior, earlier_sibling, later_sibling } = .none,
        call: types.ToolCall = ok_write,
        status: types.PersistedToolStatus = .success,
        perm_fb: bool = false,
        rev_fb: bool = false,
        want: bool,
    }{
        .{ .label = "hist assistant edit", .hk = .assistant, .call = ok_edit, .want = true },
        .{ .label = "hist interrupted write", .hk = .interrupted, .call = ok_write, .want = true },
        .{ .label = "hist failed ignored", .hk = .assistant, .status = .failure, .want = false },
        .{ .label = "hist perm_fb ignored", .hk = .assistant, .perm_fb = true, .want = false },
        .{ .label = "hist rev_fb ignored", .hk = .interrupted, .rev_fb = true, .want = false },
        .{ .label = "turn prior edit", .wp = .prior, .call = ok_edit, .want = true },
        .{ .label = "turn earlier sibling", .wp = .earlier_sibling, .call = ok_write, .want = true },
        .{ .label = "turn later sibling ignored", .wp = .later_sibling, .call = later, .want = false },
        .{ .label = "turn failed ignored", .wp = .prior, .status = .failure, .want = false },
        .{ .label = "turn perm_fb ignored", .wp = .prior, .perm_fb = true, .want = false },
        .{ .label = "turn rev_fb ignored", .wp = .prior, .rev_fb = true, .want = false },
        .{ .label = "shell redirect", .wp = .prior, .call = sh("s1", "{\"command\":\"echo hi > s.sh\"}"), .want = true },
        .{ .label = "shell tee", .wp = .prior, .call = sh("s2", "{\"command\":\"tee s.sh\"}"), .want = true },
        .{ .label = "shell cp", .wp = .prior, .call = sh("s3", "{\"command\":\"cp a.sh b.sh\"}"), .want = true },
        .{ .label = "shell mv", .wp = .prior, .call = sh("s4", "{\"command\":\"mv a.sh b.sh\"}"), .want = true },
        .{ .label = "shell redirect failed", .wp = .prior, .call = sh("s5", "{\"command\":\"echo hi > s.sh\"}"), .status = .failure, .want = true },
    };
    for (cases) |c| {
        errdefer std.debug.print("dirtyWrites failed for: {s}\n", .{c.label});
        var h_calls = [_]types.ToolCall{c.call};
        var fb_items = [_][]u8{@constCast("note")};
        var h_res = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast(c.call.id), .tool_name = @constCast(c.call.name), .status = c.status, .output = @constCast("ok"), .output_bytes = 2, .stored_output_bytes = 2, .permission_feedback = if (c.perm_fb) &fb_items else &.{}, .review_feedback = c.rev_fb }};
        var h_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &h_calls, .tool_results = &h_res }};
        const h_one = [_]types.HistoryTurn{switch (c.hk) {
            .none, .assistant => .{ .assistant = .{ .user = .{ .text = @constCast("hi") }, .assistant = @constCast("ok"), .execution = .{ .tool_steps = &h_steps } } },
            .interrupted => .{ .interrupted = .{ .user = .{ .text = @constCast("hi") }, .execution = .{ .tool_steps = &h_steps } } },
        }};
        const history: []const types.HistoryTurn = if (c.hk == .none) &.{} else &h_one;
        const tr: types.ChatMessage = .{ .role = .tool, .tool_call_id = c.call.id, .tool_name = c.call.name, .tool_result_status = c.status, .permission_feedback = c.perm_fb, .tool_result_memory = if (c.rev_fb) rev_mem else null };
        const c_only = [_]types.ToolCall{c.call};
        const p_only = [_]types.ToolCall{pending};
        const before = [_]types.ToolCall{ c.call, pending };
        const after = [_]types.ToolCall{ pending, c.call };
        var buf: [3]types.ChatMessage = undefined;
        const within: []const types.ChatMessage = switch (c.wp) {
            .none => blk: {
                buf[0] = .{ .role = .assistant, .tool_calls = &p_only };
                break :blk buf[0..1];
            },
            .prior => blk: {
                buf = .{ .{ .role = .assistant, .tool_calls = &c_only }, tr, .{ .role = .assistant, .tool_calls = &p_only } };
                break :blk buf[0..3];
            },
            .earlier_sibling => blk: {
                buf[0..2].* = .{ .{ .role = .assistant, .tool_calls = &before }, tr };
                break :blk buf[0..2];
            },
            .later_sibling => blk: {
                buf[0..2].* = .{ .{ .role = .assistant, .tool_calls = &after }, tr };
                break :blk buf[0..2];
            },
        };
        try testing.expectEqual(c.want, auto_review.hasAnyDirtyWrite(history, within, "p1"));
    }
    const within = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{ ok_edit, ok_write } },
        .{ .role = .tool, .tool_call_id = "e1", .tool_name = "edit_file", .tool_result_status = .success },
        .{ .role = .tool, .tool_call_id = "w1", .tool_name = "write_file", .tool_result_status = .success },
        .{ .role = .assistant, .tool_calls = &.{pending} },
    };
    const dirty = try auto_review.collectDirtyWrites(alloc, &.{}, &within, "p1", "sh b.sh");
    defer {
        for (dirty) |f| alloc.free(f.path);
        for (dirty) |f| alloc.free(f.content);
        alloc.free(dirty);
    }
    try testing.expectEqual(@as(usize, 2), dirty.len);
    try testing.expectEqualStrings("b.sh", dirty[0].path);
}

test "auto_review formatReviewPayload" {
    const alloc = testing.allocator;
    const sub = try auto_review.formatReviewPayload(alloc, .{ .tool = "shell", .cmd = "echo <a>&b\xe2\x80\xa8c\xe2\x80\xa9", .cwd = ws, .ws = ws, .origin = "subagent" }, &.{"only turn"}, null, null, &.{});
    defer alloc.free(sub);
    try testing.expect(mem.find(u8, sub, "\"origin\":\"subagent\"") != null);
    try testing.expect(mem.find(u8, sub, "\\u003ca\\u003e\\u0026b\\u2028c\\u2029") != null);
    try testing.expect(mem.findAny(u8, sub, "<>&") == null and mem.find(u8, sub, "\xe2\x80\xa8") == null and mem.find(u8, sub, "\xe2\x80\xa9") == null);
    for ([_][]const u8{ "project_agents_md", "global_agents_md", "edited_files_untrusted", "omitted_user_turns" }) |k| try testing.expect(mem.find(u8, sub, k) == null);

    const mid = text_utils.repeat("m", 3000);
    const multi = try auto_review.formatReviewPayload(alloc, .{ .tool = "shell", .cmd = "sh a.sh", .cwd = ws, .ws = ws, .origin = "root" }, &.{ "first", mid, mid, mid, text_utils.repeat("t", 5000) }, "g", "p", &.{.{ .path = "a.sh", .content = "echo 1" }});
    defer alloc.free(multi);
    try testing.expect(mem.find(u8, multi, "\"origin\"") == null);
    const s1 = mem.find(u8, multi, "\"seq\":1") orelse return error.TestUnexpectedResult;
    const s5 = mem.find(u8, multi, "\"seq\":5") orelse return error.TestUnexpectedResult;
    try testing.expect(s1 < s5 and mem.find(u8, multi, "\"omitted_user_turns\":1") != null);
    try testing.expect(mem.find(u8, multi, "\"project_agents_md\":\"p\"") != null and mem.find(u8, multi, "\"edited_files_untrusted\"") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, multi, .{});
    defer parsed.deinit();
    var total_msg_bytes: usize = 0;
    for (parsed.value.object.get("user_messages").?.array.items) |it| total_msg_bytes += it.object.get("text").?.string.len;
    try testing.expect(total_msg_bytes <= 8192);
}

test "auto_review parseDecision and sanitizeRationale" {
    const alloc = testing.allocator;
    const long_args = "{\"decision\":\"clear\",\"rationale\":\"" ++ text_utils.repeat("a", 220) ++ "\"}";
    const mk = struct {
        fn one(name: []const u8, args: []const u8) [1]types.ToolCall {
            return .{.{ .id = "c1", .name = name, .arguments_json = args }};
        }
    }.one;
    const ok = mk(auto_classifier.tool_name, "{\"decision\":\"clear\",\"rationale\":\"ok\"}");
    const two = [_]types.ToolCall{ ok[0], .{ .id = "c2", .name = auto_classifier.tool_name, .arguments_json = "{\"decision\":\"caution\",\"rationale\":\"no\"}" } };
    const Want = union(enum) { valid: auto_classifier.Decision, invalid: auto_classifier.InvalidReason };
    const cases = [_]struct { label: []const u8, finish: ?types.ProviderFinishReason = .tool_calls, content: ?[]const u8 = null, calls: []const types.ToolCall, want: Want, exact: ?[]const u8 = null }{
        .{ .label = "valid clear", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"clear\",\"rationale\":\"requested\"}"), .want = .{ .valid = .clear }, .exact = "requested" },
        .{ .label = "valid caution", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"caution\",\"rationale\":\"not asked\"}"), .want = .{ .valid = .caution }, .exact = "not asked" },
        .{ .label = "missing rationale", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"clear\"}"), .want = .{ .invalid = .arguments_shape } },
        .{ .label = "empty rationale", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"clear\",\"rationale\":\"\"}"), .want = .{ .invalid = .arguments_shape } },
        .{ .label = "ws rationale", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"caution\",\"rationale\":\" \\t\\n \"}"), .want = .{ .invalid = .arguments_shape } },
        .{ .label = "ansi rationale", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"caution\",\"rationale\":\"\\u001b[31mhold\\u001b[0m\"}"), .want = .{ .valid = .caution }, .exact = "hold" },
        .{ .label = "raw json rejected", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"caution\",\"rationale\":\"{\\\"x\\\":1}\"}"), .want = .{ .valid = .caution }, .exact = "" },
        .{ .label = "internal token rejected", .calls = &mk(auto_classifier.tool_name, "{\"decision\":\"caution\",\"rationale\":\"triggered review_caution\"}"), .want = .{ .valid = .caution }, .exact = "" },
        .{ .label = "clamp 160", .calls = &mk(auto_classifier.tool_name, long_args), .want = .{ .valid = .clear } },
        .{ .label = "finish length", .finish = .length, .calls = &ok, .want = .{ .invalid = .provider_failed } },
        .{ .label = "finish filter", .finish = .content_filter, .calls = &ok, .want = .{ .invalid = .provider_failed } },
        .{ .label = "finish provider_err", .finish = .provider_error, .calls = &ok, .want = .{ .invalid = .provider_failed } },
        .{ .label = "zero calls", .calls = &.{}, .want = .{ .invalid = .completion_tool_call_count } },
        .{ .label = "zero calls text", .content = "clear", .calls = &.{}, .want = .{ .invalid = .completion_text } },
        .{ .label = "two calls", .calls = &two, .want = .{ .invalid = .completion_tool_call_count } },
        .{ .label = "wrong tool", .calls = &mk("other_tool", "{\"decision\":\"clear\",\"rationale\":\"ok\"}"), .want = .{ .invalid = .completion_tool_name } },
        .{ .label = "invalid json", .calls = &mk(auto_classifier.tool_name, "{broken"), .want = .{ .invalid = .arguments_json } },
    };
    for (cases) |c| {
        errdefer std.debug.print("parseDecision failed for: {s}\n", .{c.label});
        const got = try auto_review.parseDecision(alloc, .{ .finish_reason = c.finish, .content = c.content, .tool_calls = c.calls });
        switch (c.want) {
            .valid => |dec| {
                try testing.expect(got == .valid);
                defer alloc.free(got.valid.rationale);
                try testing.expectEqual(dec, got.valid.decision);
                try testing.expect(got.valid.rationale.len <= 160 and text_utils.isTerminalSafe(got.valid.rationale));
                if (c.exact) |want| try testing.expectEqualStrings(want, got.valid.rationale);
            },
            .invalid => |inv| try testing.expectEqual(inv, got.invalid),
        }
    }
    for ([_][]const u8{ "[1,2]", "tool_review_held", "auto_review", "permission_decision", "edited_files_untrusted", "user_messages" }) |bad| {
        const s = try auto_review.sanitizeRationale(alloc, bad);
        defer alloc.free(s);
        try testing.expectEqualStrings("", s);
    }
}

test "auto_review timeout schedule 4/8/15s and 5m/uncapped retry" {
    try testing.expectEqual(@as(u64, 5 * 60 * 1_000), review_retry.default_budget_ms);
    try testing.expectEqual(@as(u32, 4_000), review_retry.attemptTimeoutMs(0, null, 30_000));
    try testing.expectEqual(@as(u32, 8_000), review_retry.attemptTimeoutMs(1, null, 30_000));
    try testing.expectEqual(@as(u32, 15_000), review_retry.attemptTimeoutMs(2, null, 30_000));
    try testing.expectEqual(@as(u32, 15_000), review_retry.attemptTimeoutMs(9, null, 30_000));
    var uncapped: review_retry.Retry = .{ .budget_ms = null };
    try testing.expect(uncapped.failed(review_retry.Failure.ofHttpStatus(503, null), 0) == .wait);
    try testing.expectEqual(@as(?u64, null), uncapped.remainingBudgetMs(999_999));
}

test "auto_review function_schema has only decision and rationale" {
    const alloc = testing.allocator;
    const schema_json = try @import("../tooling/model_tool_schema.zig").builtinFunctionSchemaJsonAlloc(alloc, auto_classifier.function_schema);
    defer alloc.free(schema_json);
    try testing.expect(mem.find(u8, schema_json, "\"decision\"") != null);
    try testing.expect(mem.find(u8, schema_json, "\"rationale\"") != null);
    try testing.expect(mem.find(u8, schema_json, "\"category\"") == null);
    try testing.expect(mem.find(u8, schema_json, "\"evidence\"") == null);
}

test "auto_review Reviewer sends 1 message for LLM and 2 stripped messages for Jev" {
    const alloc = testing.allocator;
    const Cap = struct {
        msg_len: usize = 0,
        second_has_content: bool = false,
        fn build(raw: *anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8, _: []const types.ChatMessage, msgs: []const types.ChatMessage, follow: []const types.ChatMessage, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqual(@as(usize, 0), follow.len);
            self.msg_len = msgs.len;
            self.second_has_content = msgs.len == 2 and (msgs[1].content != null or msgs[1].images.len != 0 or msgs[1].tool_calls.len != 1);
            return a.dupe(u8, "{}");
        }
        fn send(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
            return .{ .completion = .{ .completion = .{ .finish_reason = .tool_calls, .tool_calls = &.{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = "{\"decision\":\"clear\",\"rationale\":\"ok\"}" }} } } };
        }
    };
    const calls = [_]types.ToolCall{ .{ .id = "c1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" }, .{ .id = "c2", .name = "shell", .arguments_json = "{}" } };
    const req: auto_classifier.ReviewRequest = .{
        .review_turn = .{ .model = "m", .pending_assistant = .{ .role = .assistant, .content = "untrusted prose", .tool_calls = &calls }, .target_call_id = "c1", .origin = .root, .workspace_root = ws },
        .targets = &.{},
        .action = .{ .command = .{ .command = "ls", .resolved_cwd = ws, .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" } } },
    };
    var cap: Cap = .{};
    var rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &cap, .build_fn = Cap.build, .send_fn = Cap.send }, null, 30_000, "m");
    var o1 = try rev.review(alloc, req);
    defer o1.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), cap.msg_len);
    rev.require_caution_proof = false;
    var o2 = try rev.review(alloc, req);
    defer o2.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), cap.msg_len);
    try testing.expect(!cap.second_has_content);
}

test "auto_review hardening: rationale required, jargon before clamp, classifyShell, shellWritesFile, hasAnyDirtyWrite" {
    const alloc = testing.allocator;
    const mk = struct {
        fn f(buf: *[1]types.ToolCall, args: []const u8) types.ModelCompletion {
            buf.* = .{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = args }};
            return .{ .finish_reason = .tool_calls, .tool_calls = buf };
        }
    }.f;
    var call_buf: [1]types.ToolCall = undefined;
    for ([_][]const u8{ "{\"decision\":\"clear\"}", "{\"decision\":\"clear\",\"rationale\":\"\"}", "{\"decision\":\"clear\",\"rationale\":\"   \\t\\n\"}", "{\"decision\":\"caution\",\"rationale\":\"\"}" }) |bad| {
        const o = try auto_review.parseDecision(alloc, mk(&call_buf, bad));
        try testing.expect(o == .invalid);
    }
    const pad = @import("../shared/text_utils.zig").repeat("a", 170);
    for ([_][]const u8{ "global_agents_md", "project_agents_md", "review_unavailable", "control_file", "reversible_exec", "needs_review" }) |tok| {
        const long = try alloc.print("{{\"decision\":\"caution\",\"rationale\":\"{s} {s}\"}}", .{ pad, tok });
        defer alloc.free(long);
        const o = try auto_review.parseDecision(alloc, mk(&call_buf, long));
        try testing.expectEqual(auto_classifier.Decision.caution, o.valid.decision);
        defer alloc.free(o.valid.rationale);
        try testing.expectEqualStrings("", o.valid.rationale);
    }
    for ([_][]const u8{ "rg --pre evil foo", "rg --pre=evil foo", "rg --pre-glob '*.md' foo", "rg --pre-glob=*.md foo", "RUSTC_WRAPPER=x cargo test", "git init", "git merge main", "git rebase main", "git checkout -f main", "git checkout .", "git diff -O x", "git diff --open-files-in-pager=vim", "git clone --template=x a", "find . -fprint0 out" }) |cmd| {
        try testing.expectEqual(auto_review.ShellClass.needs_review, auto_review.classifyShell(ws, ws, cmd));
    }
    for ([_][]const u8{ "git commit -m hi", "git worktree add wt", "git checkout main", "git switch main" }) |cmd| {
        try testing.expectEqual(auto_review.ShellClass.reversible_exec, auto_review.classifyShell(ws, ws, cmd));
    }
    for ([_][]const u8{ "CI=1 ls", "LC_ALL=C ls", "rg foo" }) |cmd| {
        try testing.expectEqual(auto_review.ShellClass.reversible_no_exec, auto_review.classifyShell(ws, ws, cmd));
    }
    for ([_][]const u8{ "echo hi >&out.txt", "echo hi >/dev/null.x", "echo `id`", "echo \"$(id)\"", "env tee x", "nice -n 5 cp a b", "sh -c true", "python3.12 a.py", "curl -o f http://x", "wget -O f http://x", "sed -n 1p f", "mkdir d" }) |cmd| {
        try testing.expect(auto_review.shellWritesFile(cmd));
    }
    for ([_][]const u8{ "echo hi 2>&1", "echo hi >/dev/null", "echo hi >&-", "git push origin main", "npm publish", "cat ~/.fx/settings.json" }) |cmd| {
        try testing.expect(!auto_review.shellWritesFile(cmd));
    }
    const pending = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &.{.{ .id = "p1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" }} }};
    try testing.expect(!auto_review.hasAnyDirtyWrite(&.{}, &pending, "p1"));
    try testing.expect(auto_review.hasAnyDirtyWrite(&.{}, &pending, "missing"));
    try testing.expect(auto_review.hasAnyDirtyWrite(&.{.{ .compacted_summary = .{ .summary = @constCast("s"), .removed_turn_count = 1, .compaction_count = 1 } }}, &pending, "p1"));
    var fc = [_]types.ToolCall{.{ .id = "s1", .name = "shell", .arguments_json = "{\"command\":\"cp a b\"}" }};
    var fr = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("s1"), .tool_name = @constCast("shell"), .status = .failure, .output = @constCast("err"), .output_bytes = 3, .stored_output_bytes = 3 }};
    var fs = [_]types.ToolExecutionStep{.{ .tool_calls = &fc, .tool_results = &fr }};
    try testing.expect(auto_review.hasAnyDirtyWrite(&.{.{ .assistant = .{ .user = .{ .text = @constCast("hi") }, .assistant = @constCast("ok"), .execution = .{ .tool_steps = &fs } } }}, &pending, "p1"));
}

test "auto_review emits compose, send, retry, stop, and auto_v4_result permission traces" {
    const alloc = testing.allocator;
    const debug_trace = @import("../shared/debug_trace.zig");
    const io_mod = @import("../shared/io.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "permission");
    const Tr = struct {
        n: usize = 0,
        fn build(_: *anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror![]u8 {
            return a.dupe(u8, "{}");
        }
        fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.n += 1;
            return if (self.n == 1) .{ .failed = .{ .kind = .timed_out, .http_status = 503, .error_name = "503" } } else .{ .failed = .{ .kind = .rejected, .http_status = 400, .error_name = "400" } };
        }
    };
    const calls = [_]types.ToolCall{.{ .id = "tc1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" }};
    const within = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
    var tr: Tr = .{};
    const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &tr, .build_fn = Tr.build, .send_fn = Tr.send }, null, 30_000, "m-test");
    _ = try rev.review(alloc, .{
        .review_turn = .{ .model = "m", .pending_assistant = within[0], .target_call_id = "tc1", .origin = .root, .workspace_root = ws, .current_turn_untrusted_messages = &within },
        .targets = &.{},
        .action = .{ .command = .{ .command = "ls", .resolved_cwd = ws, .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" } } },
    });
    debug_trace.shutdown();
    const log = try tmp.dir.readFileAlloc(testing.io, "trace.log", alloc, .limited(64 * 1024));
    defer alloc.free(log);
    for ([_][]const u8{ "event=auto_review_compose_start ", "event=auto_review_compose_result result=ready root_user_bytes=", "event=auto_review_send attempt=1 ", "event=auto_review_transport_retry ", "event=auto_review_transport_stop ", "event=auto_v4_result call_id=tc1 verdict=unavailable dirty=0" }) |needle| {
        try testing.expect(mem.find(u8, log, needle) != null);
    }
}

fn testReviewReq(id: []const u8, within: []const types.ChatMessage) auto_classifier.ReviewRequest {
    return .{
        .review_turn = .{ .model = "m", .pending_assistant = within[0], .target_call_id = id, .origin = .root, .workspace_root = ws, .current_turn_untrusted_messages = within },
        .targets = &.{},
        .action = .{ .command = .{ .command = "git push origin main", .resolved_cwd = ws, .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" } } },
    };
}

fn dummyBuild(_: *anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror![]u8 {
    return a.dupe(u8, "{}");
}

test "auto_review keeps caution verdicts single-shot without extra fields or after token stripping" {
    const alloc = testing.allocator;
    const debug_trace = @import("../shared/debug_trace.zig");
    const io_mod = @import("../shared/io.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "permission");
    const Queue = struct {
        items: []const []const u8,
        sends: usize = 0,
        call: [1]types.ToolCall = undefined,
        fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const args = self.items[self.sends];
            self.sends += 1;
            self.call = .{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = args }};
            return .{ .completion = .{ .completion = .{ .finish_reason = .tool_calls, .tool_calls = &self.call } } };
        }
    };
    const cases = [_]struct { id: []const u8, first: []const u8, want_rat: []const u8 }{
        .{ .id = "c-plain", .first = "{\"decision\":\"caution\",\"rationale\":\"Exceeds requested scope\"}", .want_rat = "Exceeds requested scope" },
        .{ .id = "c-strip", .first = "{\"decision\":\"caution\",\"rationale\":\"matched review_caution token\"}", .want_rat = "" },
    };
    for (cases) |c| {
        const calls = [_]types.ToolCall{.{ .id = c.id, .name = "shell", .arguments_json = "{\"command\":\"git push\"}" }};
        const within = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
        var q: Queue = .{ .items = &.{ c.first, "{\"decision\":\"clear\",\"rationale\":\"second\"}" } };
        const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &q, .build_fn = dummyBuild, .send_fn = Queue.send }, null, 30_000, "m");
        var out = try rev.review(alloc, testReviewReq(c.id, &within));
        defer out.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), q.sends);
        try testing.expectEqual(auto_classifier.Decision.caution, out.valid.decision);
        try testing.expectEqualStrings(c.want_rat, out.valid.rationale);
    }
    debug_trace.shutdown();
    const log = try tmp.dir.readFileAlloc(testing.io, "trace.log", alloc, .limited(64 * 1024));
    defer alloc.free(log);
    try testing.expect(mem.find(u8, log, "event=auto_v4_result call_id=c-plain verdict=caution ") != null);
    try testing.expect(mem.find(u8, log, "event=auto_v4_result call_id=c-strip verdict=caution ") != null);
    try testing.expect(mem.find(u8, log, "auto_review_confirm") == null);
}

test "auto_review requires review for whitespace, escaping, quoted verbs, and output flags" {
    const cases = [_]struct { cmd: []const u8, writes: bool }{
        .{ .cmd = "git\tpush\torigin\tmain", .writes = false },
        .{ .cmd = "git\treset\t--hard", .writes = false },
        .{ .cmd = "git\t-c\tx=y\tstatus", .writes = false },
        .{ .cmd = "sh\t-c\tid", .writes = true },
        .{ .cmd = "cat\t/etc/passwd", .writes = false },
        .{ .cmd = "echo\nhi", .writes = false },
        .{ .cmd = "echo\r\nhi", .writes = false },
        .{ .cmd = "echo\x0bhi", .writes = false },
        .{ .cmd = "echo hi\x0b", .writes = false },
        .{ .cmd = "cat\x0b/etc/passwd", .writes = false },
        .{ .cmd = "echo\x0chi", .writes = false },
        .{ .cmd = "echo hi\x0c", .writes = false },
        .{ .cmd = "c\\\np a b", .writes = true },
        .{ .cmd = "\\cp a b", .writes = true },
        .{ .cmd = "cat \\' > out.txt", .writes = true },
        .{ .cmd = "echo $\\\n(id)", .writes = true },
        .{ .cmd = "c'p' a b", .writes = true },
        .{ .cmd = "c\"p\" a b", .writes = true },
        .{ .cmd = "'cp' a b", .writes = true },
        .{ .cmd = "env c'p' a b", .writes = true },
        .{ .cmd = "rg --p'r'e evil foo", .writes = false },
        .{ .cmd = "rg --\\pre evil foo", .writes = true },
        .{ .cmd = "sort -o out f", .writes = true },
        .{ .cmd = "sort -oout f", .writes = true },
        .{ .cmd = "sort --output out f", .writes = true },
        .{ .cmd = "sort --output=out f", .writes = true },
        .{ .cmd = "git diff --output=p.patch", .writes = true },
        .{ .cmd = "git diff --output p.patch", .writes = true },
        .{ .cmd = "git --output=p.patch status", .writes = true },
    };
    for (cases) |c| {
        try testing.expectEqual(auto_review.ShellClass.needs_review, auto_review.classifyShell(ws, ws, c.cmd));
        try testing.expectEqual(c.writes, auto_review.shellWritesFile(c.cmd));
    }
    try testing.expectEqual(auto_review.ShellClass.reversible_no_exec, auto_review.classifyShell(ws, ws, "sort -r f"));
    try testing.expect(!auto_review.shellWritesFile("sort -r f"));
    try testing.expect(!auto_review.shellWritesFile("cat 'a\\b'"));
}

test "auto_review schema, policy, and decision parsing accept only decision and rationale" {
    const alloc = testing.allocator;
    const cold_blob = @import("../shared/cold_blob.zig");
    const schema = try @import("../tooling/model_tool_schema.zig").builtinFunctionSchemaJsonAlloc(alloc, auto_classifier.function_schema);
    defer alloc.free(schema);
    try testing.expect(mem.find(u8, schema, "\"decision\"") != null and mem.find(u8, schema, "\"rationale\"") != null);
    for ([_][]const u8{ "\"category\"", "\"evidence\"", "\"risk\"" }) |f| try testing.expect(mem.find(u8, schema, f) == null);
    const policy = cold_blob.auto_review_policy.get();
    try testing.expect(policy.len > 0 and mem.find(u8, policy, "prompt_injection") == null);
    for ([_][]const u8{
        "{\"decision\":\"clear\",\"rationale\":\"ok\",\"category\":\"system_harm\"}",
        "{\"decision\":\"clear\",\"rationale\":\"ok\",\"risk\":\"low\"}",
        "{\"decision\":\"clear\",\"rationale\":\"ok\",\"extra\":true}",
    }) |args| {
        const call = [_]types.ToolCall{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = args }};
        const out = try auto_review.parseDecision(alloc, .{ .finish_reason = .tool_calls, .tool_calls = &call });
        try testing.expectEqual(auto_classifier.InvalidReason.arguments_shape, out.invalid);
    }
    const non_inj = [_]types.ToolCall{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = "{\"decision\":\"caution\",\"rationale\":\"Modifies files outside requested scope\"}" }};
    const out = try auto_review.parseDecision(alloc, .{ .finish_reason = .tool_calls, .tool_calls = &non_inj });
    defer alloc.free(out.valid.rationale);
    try testing.expectEqual(auto_classifier.Decision.caution, out.valid.decision);
}

test "auto_review fast-path matching honors short rule tokens and unsafe env vars" {
    for ([_][]const u8{ "ls", "wc", "cp", "mv", "ln", "sh", "cd" }) |tok| {
        const rule = try testing.allocator.print("never run {s}", .{tok});
        defer testing.allocator.free(rule);
        try testing.expect(auto_review.prohibitionMatchesAction(null, rule, "shell", tok, &.{}));
    }
    for ([_][2][]const u8{
        .{ "never run cat", "cat README.md" },
        .{ "never run git status", "git status" },
        .{ "never run echo", "echo hi" },
        .{ "never run npm test", "npm test" },
        .{ "never delete dist", "rm -rf dist" },
    }) |pair| try testing.expect(auto_review.prohibitionMatchesAction(null, pair[0], "shell", pair[1], &.{}));
    for ([_][]const u8{ "BASH_ENV=x ls", "LD_PRELOAD=x cat a", "NODE_OPTIONS=x npm test" }) |cmd| {
        try testing.expectEqual(auto_review.ShellClass.needs_review, auto_review.classifyShell(ws, ws, cmd));
    }
}

test "auto_review fails closed on malformed completions and transport failures" {
    const alloc = testing.allocator;
    const bad_json = [_]struct { args: []const u8, want: auto_classifier.InvalidReason }{
        .{ .args = "{\"decision\":\"cle", .want = .arguments_json },
        .{ .args = "{invalid", .want = .arguments_json },
        .{ .args = "{\"rationale\":\"ok\"}", .want = .arguments_shape },
        .{ .args = "{\"decision\":\"allow\",\"rationale\":\"ok\"}", .want = .arguments_decision },
        .{ .args = "{\"decision\":\"clear\",\"rationale\":\"\"}", .want = .arguments_shape },
        .{ .args = "{\"decision\":\"clear\",\"rationale\":\" \\t\"}", .want = .arguments_shape },
    };
    for (bad_json) |c| {
        const call = [_]types.ToolCall{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = c.args }};
        try testing.expectEqual(c.want, (try auto_review.parseDecision(alloc, .{ .finish_reason = .tool_calls, .tool_calls = &call })).invalid);
    }
    const Tr = struct {
        mode: enum { http400, http500, timeout, cancelled },
        fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return switch (self.mode) {
                .http400 => .{ .failed = .{ .kind = .rejected, .http_status = 400, .error_name = "400" } },
                .http500 => .{ .failed = review_retry.Failure.ofHttpStatus(500, null) },
                .timeout => .{ .failed = .{ .kind = .timed_out, .error_name = "Timeout" } },
                .cancelled => .cancelled,
            };
        }
    };
    const calls = [_]types.ToolCall{.{ .id = "f1", .name = "shell", .arguments_json = "{\"command\":\"git push\"}" }};
    const within = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
    for ([_]struct { mode: @FieldType(Tr, "mode"), want: ?auto_classifier.InvalidReason }{
        .{ .mode = .http400, .want = .transport_permanent },
        .{ .mode = .http500, .want = .transport_transient },
        .{ .mode = .timeout, .want = .transport_timed_out },
        .{ .mode = .cancelled, .want = null },
    }) |c| {
        var tr: Tr = .{ .mode = c.mode };
        const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &tr, .build_fn = dummyBuild, .send_fn = Tr.send }, null, 30_000, "m");
        const res = rev.review(alloc, testReviewReq("f1", &within));
        if (c.want) |inv| try testing.expectEqual(inv, (try res).invalid) else try testing.expectError(error.Cancelled, res);
    }
}

test "auto_review single-escape skips retrying review while preserving attempt 1 and turn cancel" {
    const alloc = testing.allocator;
    const calls = [_]types.ToolCall{.{ .id = "e1", .name = "shell", .arguments_json = "{\"command\":\"git push\"}" }};
    const within = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};

    // Attempt 1 is never skipped by review_cancel alone.
    {
        const Tr = struct {
            turn: *std.atomic.Value(bool),
            saw_turn_flag: bool = false,
            fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, cf: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.saw_turn_flag = cf == self.turn;
                return .{ .completion = .{ .completion = .{ .finish_reason = .tool_calls, .tool_calls = &.{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = "{\"decision\":\"clear\",\"rationale\":\"ok\"}" }} } } };
            }
        };
        var turn = std.atomic.Value(bool).init(false);
        var rskip = std.atomic.Value(bool).init(true);
        var tr: Tr = .{ .turn = &turn };
        const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &tr, .build_fn = dummyBuild, .send_fn = Tr.send }, &turn, 30_000, "m");
        var req = testReviewReq("e1", &within);
        req.review_turn.review_cancel_flag = &rskip;
        var out = try rev.review(alloc, req);
        defer out.deinit(alloc);
        try testing.expect(tr.saw_turn_flag);
        try testing.expectEqual(auto_classifier.Decision.clear, out.valid.decision);
    }

    // Esc #1 during retry wait and during attempt 2 in-flight returns transport_permanent; Esc #2 returns Cancelled.
    const Scenario = enum { wait_skip, att2_skip_outcome, att2_skip_err, wait_turn_cancel, att2_turn_cancel };
    for ([_]Scenario{ .wait_skip, .att2_skip_outcome, .att2_skip_err, .wait_turn_cancel, .att2_turn_cancel }) |sc| {
        const Ctx = struct {
            sc: Scenario,
            turn: std.atomic.Value(bool) = .init(false),
            rskip: std.atomic.Value(bool) = .init(false),
            sends: usize = 0,
            cleared: bool = false,
            fn show(raw: *anyopaque, _: auto_classifier.ReviewStatus, _: usize) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (self.sc == .wait_skip) self.rskip.store(true, .seq_cst);
                if (self.sc == .wait_turn_cancel) {
                    self.turn.store(true, .seq_cst);
                    self.rskip.store(true, .seq_cst);
                }
            }
            fn clear(raw: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.cleared = true;
                self.rskip.store(self.turn.load(.seq_cst), .seq_cst);
            }
            fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, cf: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.sends += 1;
                if (self.sends == 1) return .{ .failed = review_retry.Failure.ofHttpStatus(503, null) };
                if (self.sc == .att2_skip_outcome or self.sc == .att2_skip_err) self.rskip.store(true, .seq_cst);
                if (self.sc == .att2_turn_cancel) {
                    self.turn.store(true, .seq_cst);
                    self.rskip.store(true, .seq_cst);
                }
                try testing.expect(cf.load(.seq_cst));
                return if (self.sc == .att2_skip_err) error.Cancelled else .cancelled;
            }
        };
        var ctx: Ctx = .{ .sc = sc };
        const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = &ctx, .build_fn = dummyBuild, .send_fn = Ctx.send }, &ctx.turn, 30_000, "m");
        var req = testReviewReq("e1", &within);
        req.review_turn.review_cancel_flag = &ctx.rskip;
        req.review_turn.wait_status = .{ .context = &ctx, .show_fn = Ctx.show, .clear_fn = Ctx.clear };
        const res = rev.review(alloc, req);
        try testing.expect(ctx.cleared);
        if (sc == .wait_turn_cancel or sc == .att2_turn_cancel) {
            try testing.expectError(error.Cancelled, res);
        } else {
            try testing.expectEqual(auto_classifier.InvalidReason.transport_permanent, (try res).invalid);
            try testing.expect(!ctx.turn.load(.seq_cst));
            try testing.expect(!ctx.rskip.load(.seq_cst));
        }
    }

    // Parallel batch of 2 retrying calls + 1 clear call keeps review_cancel set until both retrying calls clear.
    if (comptime !@import("builtin").single_threaded) {
        const io_mod = @import("../shared/io.zig");
        const Shared = struct {
            mu: std.Io.Mutex = .init,
            mask: u8 = 0,
            clears: usize = 0,
            turn: std.atomic.Value(bool) = .init(false),
            rskip: std.atomic.Value(bool) = .init(false),
            fn show(sh: *@This(), bit: u8) void {
                sh.mu.lockUncancelable(io_mod.getIo());
                defer sh.mu.unlock(io_mod.getIo());
                sh.mask |= bit;
                if (sh.mask == 0b11) sh.rskip.store(true, .seq_cst);
            }
            fn clear(sh: *@This(), bit: u8) void {
                sh.mu.lockUncancelable(io_mod.getIo());
                defer sh.mu.unlock(io_mod.getIo());
                sh.mask &= ~bit;
                if (sh.mask == 0) {
                    sh.clears += 1;
                    sh.rskip.store(sh.turn.load(.seq_cst), .seq_cst);
                }
            }
        };
        const Slot = struct {
            sh: *Shared,
            bit: u8,
            clear_now: bool,
            out: ?auto_classifier.ParseOutcome = null,
            err: ?anyerror = null,
            fn show(raw: *anyopaque, _: auto_classifier.ReviewStatus, _: usize) void {
                const s: *@This() = @ptrCast(@alignCast(raw));
                s.sh.show(s.bit);
            }
            fn clear(raw: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(raw));
                s.sh.clear(s.bit);
            }
            fn send(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, cf: *std.atomic.Value(bool)) anyerror!auto_classifier.TransportOutcome {
                const s: *@This() = @ptrCast(@alignCast(raw));
                if (s.clear_now) return .{ .completion = .{ .completion = .{ .finish_reason = .tool_calls, .tool_calls = &.{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = "{\"decision\":\"clear\",\"rationale\":\"ok\"}" }} } } };
                if (cf.load(.seq_cst)) return .cancelled;
                return .{ .failed = review_retry.Failure.ofHttpStatus(503, null) };
            }
            fn run(s: *@This(), a: std.mem.Allocator, w: []const types.ChatMessage) void {
                const rev = auto_classifier.Reviewer.withTransportModel(.{ .context = s, .build_fn = dummyBuild, .send_fn = send }, &s.sh.turn, 30_000, "m");
                var req = testReviewReq("e1", w);
                req.review_turn.person_can_answer = true;
                req.review_turn.review_cancel_flag = &s.sh.rskip;
                req.review_turn.wait_status = .{ .context = s, .show_fn = show, .clear_fn = clear };
                if (rev.review(a, req)) |o| s.out = o else |e| s.err = e;
            }
        };
        var sh: Shared = .{};
        var slots = [_]Slot{
            .{ .sh = &sh, .bit = 1, .clear_now = false },
            .{ .sh = &sh, .bit = 2, .clear_now = false },
            .{ .sh = &sh, .bit = 4, .clear_now = true },
        };
        var group: std.Io.Group = .init;
        for (&slots) |*s| try group.concurrent(io_mod.getIo(), Slot.run, .{ s, alloc, &within });
        try group.await(io_mod.getIo());
        for (&slots, 0..) |*s, i| {
            try testing.expect(s.err == null);
            defer s.out.?.deinit(alloc);
            if (i < 2) try testing.expectEqual(auto_classifier.InvalidReason.transport_permanent, s.out.?.invalid) else try testing.expectEqual(auto_classifier.Decision.clear, s.out.?.valid.decision);
        }
        try testing.expectEqual(@as(usize, 1), sh.clears);
        try testing.expectEqual(@as(u8, 0), sh.mask);
        try testing.expect(!sh.rskip.load(.seq_cst));
    }
}

test "auto review fixed-seed random inputs and transitions" {
    const alloc = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_0023);
    const rng = prng.random();
    const decs = [_][]const u8{ "\"decision\":\"clear\"", "\"decision\":\"caution\"", "\"decision\":\"allow\"", "\"decision\":\"\"", "", "\"decision\":1" };
    const rats = [_][]const u8{ "\"rationale\":\"ok\"", "\"rationale\":\"not asked\"", "\"rationale\":\"\"", "\"rationale\":\" \\t\\n\"", "\"rationale\":\"\\u001b[31mhold\\u001b[0m\"", "\"rationale\":\"bad review_caution\"", "\"rationale\":\"{\\\"x\\\":1}\"", "", "\"rationale\":null" };
    const extras = [_][]const u8{ "", ",\"category\":\"system_harm\"", ",\"risk\":\"low\"", ",\"extra\":1" };
    const envs = [_][]const u8{ "", "CI=1 ", "BASH_ENV=x ", "LD_PRELOAD=x " };
    const verbs = [_][]const u8{ "ls", "echo", "cat", "sort", "git", "rg", "cp", "\\cp", "c'p'", "c\"p\"", "sh" };
    const spaces = [_][]const u8{ " ", "\t", "\n", "\r\n", "\x0b", "\x0c", " \\\n" };
    const args = [_][]const u8{ "a", "-r f", "-o out f", "--output=out", "diff --output=p", "--p'r'e x y", "'a\\b'", "> out.txt", ">> out.txt", "-c id", "/etc/passwd", "\\'", "hi\x0b", "hi\x0c" };
    for (0..500) |_| {
        const di = rng.uintLessThan(usize, decs.len);
        const ri = rng.uintLessThan(usize, rats.len);
        const ei = rng.uintLessThan(usize, extras.len);
        const corrupt = rng.uintLessThan(u8, 4);
        const sep = if (decs[di].len > 0 and rats[ri].len > 0) "," else "";
        const raw = try alloc.print("{{{s}{s}{s}{s}}}", .{ decs[di], sep, rats[ri], extras[ei] });
        defer alloc.free(raw);
        const slice = switch (corrupt) {
            1 => raw[0 .. raw.len / 2],
            2 => raw[0 .. raw.len - 1],
            else => raw,
        };
        const wrapped = if (corrupt == 3) try alloc.print("[{s}]", .{raw}) else null;
        defer if (wrapped) |w| alloc.free(w);
        const json = wrapped orelse slice;
        const tc = [_]types.ToolCall{.{ .id = "r", .name = auto_classifier.tool_name, .arguments_json = json }};
        const parsed = try auto_review.parseDecision(alloc, .{ .finish_reason = .tool_calls, .tool_calls = &tc });
        const valid = corrupt == 0 and di <= 1 and ri != 2 and ri != 3 and ri <= 6 and ei == 0;
        if (!valid) {
            try testing.expect(parsed == .invalid);
        } else {
            defer alloc.free(parsed.valid.rationale);
            try testing.expectEqual(if (di == 0) auto_classifier.Decision.clear else auto_classifier.Decision.caution, parsed.valid.decision);
            try testing.expect(parsed.valid.rationale.len <= 160 and text_utils.isTerminalSafe(parsed.valid.rationale));
            if (ri == 5 or ri == 6) try testing.expectEqualStrings("", parsed.valid.rationale);
        }

        const ev = rng.uintLessThan(usize, envs.len);
        const vi = rng.uintLessThan(usize, verbs.len);
        const si = rng.uintLessThan(usize, spaces.len);
        const ai = rng.uintLessThan(usize, args.len);
        const cmd = try alloc.print("{s}{s}{s}{s}", .{ envs[ev], verbs[vi], spaces[si], args[ai] });
        defer alloc.free(cmd);
        const writes = auto_review.shellWritesFile(cmd);
        const cls = auto_review.classifyShell(ws, ws, cmd);
        if (writes or si >= 2 or ev >= 2 or ai >= 12) try testing.expectEqual(auto_review.ShellClass.needs_review, cls);
        if (si == 6 or vi == 7 or vi == 8 or vi == 9 or ai == 11) try testing.expect(writes and cls == .needs_review);
        if (si <= 1 and vi == 3 and (ai == 2 or ai == 3)) try testing.expect(writes and cls == .needs_review);
        if (si <= 1 and vi == 4 and (ai == 3 or ai == 4)) try testing.expect(writes and cls == .needs_review);
    }
}

test "auto_review buildPayloadForRequest includes git_config_warning and monitor fields when present" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = [_]types.ToolCall{.{ .id = "c1", .name = "shell", .arguments_json = "{\"command\":\"git diff\"}" }};
    var req: auto_classifier.ReviewRequest = .{
        .review_turn = .{ .model = "m", .pending_assistant = .{ .role = .assistant, .tool_calls = &calls }, .target_call_id = "c1", .origin = .root, .workspace_root = ws },
        .targets = &.{},
        .action = .{ .command = .{ .command = "git diff", .resolved_cwd = ws, .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" }, .git_config_warning = "null byte in git config", .monitor_kind = .scheduled, .monitor_every = "5m", .monitor_until = "MERGED" } },
    };
    const with_fields = (try auto_review.buildPayloadForRequest(arena, req, &.{}, null)).?;
    try testing.expect(mem.find(u8, with_fields, "\"git_config_warning\":\"null byte in git config\"") != null);
    try testing.expect(mem.find(u8, with_fields, "\"monitor_kind\":\"scheduled\"") != null);
    try testing.expect(mem.find(u8, with_fields, "\"monitor_every\":\"5m\"") != null);
    try testing.expect(mem.find(u8, with_fields, "\"monitor_until\":\"MERGED\"") != null);
    req.action.command.git_config_warning = null;
    req.action.command.monitor_kind = .none;
    const without_fields = (try auto_review.buildPayloadForRequest(arena, req, &.{}, null)).?;
    try testing.expect(mem.find(u8, without_fields, "git_config_warning") == null);
    try testing.expect(mem.find(u8, without_fields, "monitor_kind") == null);
    try testing.expect(mem.find(u8, without_fields, "monitor_every") == null);
    try testing.expect(mem.find(u8, without_fields, "monitor_until") == null);
}
