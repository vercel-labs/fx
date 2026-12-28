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
    defer auto_review.freeEditedFiles(alloc, dirty);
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
    try testing.expectEqual(review_retry.Retry.Next.wait, uncapped.failed(review_retry.Failure.ofHttpStatus(503, null), 0));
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
        fn f(args: []const u8) types.ModelCompletion {
            return .{ .finish_reason = .tool_calls, .tool_calls = &.{.{ .id = "d", .name = auto_classifier.tool_name, .arguments_json = args }} };
        }
    }.f;
    for ([_][]const u8{ "{\"decision\":\"clear\"}", "{\"decision\":\"clear\",\"rationale\":\"\"}", "{\"decision\":\"clear\",\"rationale\":\"   \\t\\n\"}", "{\"decision\":\"caution\",\"rationale\":\"\"}" }) |bad| {
        const o = try auto_review.parseDecision(alloc, mk(bad));
        try testing.expect(o == .invalid);
    }
    const pad = @import("../shared/text_utils.zig").repeat("a", 170);
    for ([_][]const u8{ "global_agents_md", "project_agents_md", "review_unavailable", "control_file", "reversible_exec", "needs_review" }) |tok| {
        const long = try std.fmt.allocPrint(alloc, "{{\"decision\":\"caution\",\"rationale\":\"{s} {s}\"}}", .{ pad, tok });
        defer alloc.free(long);
        const o = try auto_review.parseDecision(alloc, mk(long));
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
