//! Tests the hooks contract: the host front door, the libfx exports, the
//! limits, and the exact message texts of `behaviors.md`.

const std = @import("std");
const host = @import("hooks.zig");
const steps = @import("steps.zig");
const hooks_lib = @import("libfx_hooks");

const Writer = std.Io.Writer;

fn written(alloc: std.mem.Allocator, comptime func: anytype, args: anytype) ![]u8 {
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try @call(.auto, func, .{&out.writer} ++ args);
    return alloc.dupe(u8, out.written());
}

test "the libfx hooks front door exports the contract" {
    _ = &hooks_lib.parseFile;
    _ = &hooks_lib.fits;
    _ = &hooks_lib.hashInput;
    _ = &hooks_lib.encodeInput;
    _ = &hooks_lib.readAnswer;
    _ = &hooks_lib.merge;
    _ = &hooks_lib.messages.writeDuplicateAcross;
    _ = &hooks_lib.messages.writeTrustRefused;
    _ = &hooks_lib.messages.writeNewOwnHooks;
    _ = &hooks_lib.messages.writeNewProjectHooks;
    _ = &hooks_lib.messages.writeGoneHook;
    _ = @typeInfo(hooks_lib.Tag);
    _ = @typeInfo(hooks_lib.NotificationKind);
    _ = @typeInfo(hooks_lib.Payload(.stop));
    _ = @typeInfo(hooks_lib.Event);
    _ = @typeInfo(hooks_lib.IfBroken);
    _ = @typeInfo(hooks_lib.Hook);
    _ = @typeInfo(hooks_lib.Source);
    _ = @typeInfo(hooks_lib.ParsedFile);
    _ = @typeInfo(hooks_lib.Problem);
    _ = @typeInfo(hooks_lib.Loaded);
    _ = @typeInfo(hooks_lib.OldFormat);
    _ = @typeInfo(hooks_lib.Refusal);
    _ = @typeInfo(hooks_lib.Exit);
    _ = @typeInfo(hooks_lib.NotStarted);
    _ = @typeInfo(hooks_lib.Cause);
    _ = @typeInfo(hooks_lib.Answer);
    _ = @typeInfo(hooks_lib.Denial);
    _ = @typeInfo(hooks_lib.Verdict);
    _ = @typeInfo(hooks_lib.Answered);
}

test "the host hooks trust module exports its contract" {
    const trust = @import("trust.zig");
    _ = trust.own_file_relative;
    _ = trust.project_file_relative;
    _ = &trust.ownFilePath;
    _ = &trust.projectFilePath;
    _ = &trust.hookHash;
    _ = &trust.goneHooks;
    _ = @typeInfo(trust.State);
    _ = @typeInfo(trust.Failure);
    _ = @typeInfo(trust.Load);
    _ = @typeInfo(trust.ReviewedHook);
    _ = @typeInfo(trust.McpResult);
    _ = @typeInfo(trust.Change);
    _ = @typeInfo(trust.FolderTrust);
    _ = @typeInfo(trust.Gate);
    _ = &trust.load;
    _ = &trust.state;
    _ = &trust.approve;
    _ = &trust.forget;
    _ = &trust.forgetHook;
    _ = &trust.disable;
    _ = &trust.enable;
}

test "the host hooks front door exports the runner types" {
    _ = @typeInfo(host.Scope);
    _ = @typeInfo(host.Cancel);
    _ = @typeInfo(host.Check);
    _ = @typeInfo(host.Step);
    _ = @typeInfo(host.NoticeSink);
    _ = @typeInfo(host.Options);
}

test "the host hooks front door returns no outcome for each event" {
    const alloc = std.testing.allocator;
    const scope: host.Scope = .{ .session_id = "session-1", .cwd = "/project" };
    const cancel: host.Cancel = .none;
    var hooks: host.Hooks = .{};

    const pre = try hooks.run(alloc, .pre_tool_use, .{
        .tool_use_id = "call_1",
        .tool_name = "shell",
        .tool_input = "{}",
    }, scope, cancel);
    try std.testing.expect(pre.deny == null);
    try std.testing.expect(!pre.allow);
    try std.testing.expectEqual(@as(usize, 0), pre.messages.len);

    const prompt = try hooks.run(alloc, .user_prompt_submit, .{ .prompt = "hello" }, scope, cancel);
    try std.testing.expect(prompt.deny == null);
    try std.testing.expect(prompt.context == null);

    const post = try hooks.run(alloc, .post_tool_use, .{
        .tool_use_id = "call_1",
        .tool_name = "shell",
        .tool_input = "{}",
        .tool_result = "ok",
    }, scope, cancel);
    try std.testing.expect(post.context == null);

    const start = try hooks.run(alloc, .session_start, {}, scope, cancel);
    try std.testing.expect(start.context == null);

    const stop = try hooks.run(alloc, .stop, .{ .continuation_active = false }, scope, cancel);
    try std.testing.expect(stop.continue_reason == null);

    const notification = try hooks.run(alloc, .notification, .{
        .kind = .question,
        .message = "Pick one",
    }, scope, cancel);
    try std.testing.expectEqual(@as(usize, 0), notification.messages.len);
}

test "Outcome of Stop has no deny field" {
    try std.testing.expect(@hasField(hooks_lib.Outcome(.pre_tool_use), "deny"));
    try std.testing.expect(@hasField(hooks_lib.Outcome(.user_prompt_submit), "deny"));
    try std.testing.expect(!@hasField(hooks_lib.Outcome(.post_tool_use), "deny"));
    try std.testing.expect(!@hasField(hooks_lib.Outcome(.session_start), "deny"));
    try std.testing.expect(!@hasField(hooks_lib.Outcome(.stop), "deny"));
    try std.testing.expect(!@hasField(hooks_lib.Outcome(.notification), "deny"));
    try std.testing.expect(@hasField(hooks_lib.Outcome(.stop), "continue_reason"));
}

test "limits have the designed values" {
    try std.testing.expectEqual(@as(usize, 8), hooks_lib.limits.max_hooks_running);
    try std.testing.expectEqual(@as(u8, 3), hooks_lib.limits.max_stop_continuations);
    try std.testing.expectEqual(@as(usize, 256), hooks_lib.limits.max_hooks_per_file);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), hooks_lib.limits.max_file_bytes);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), hooks_lib.limits.max_stdout_bytes);
    try std.testing.expectEqual(@as(usize, 4 * 1024), hooks_lib.limits.max_stderr_bytes);
    try std.testing.expectEqual(@as(usize, 200), hooks_lib.limits.max_stderr_chars_in_message);
    try std.testing.expectEqual(@as(usize, 10_000), hooks_lib.limits.max_text_chars);
    try std.testing.expectEqual(@as(u32, 60), hooks_lib.limits.default_timeout_seconds);
    try std.testing.expectEqual(@as(u32, 1), hooks_lib.limits.min_timeout_seconds);
    try std.testing.expectEqual(@as(u32, 600), hooks_lib.limits.max_timeout_seconds);
}

test "the six events keep their file names" {
    try std.testing.expectEqualStrings("PreToolUse", hooks_lib.Tag.pre_tool_use.fileName());
    try std.testing.expectEqualStrings("PostToolUse", hooks_lib.Tag.post_tool_use.fileName());
    try std.testing.expectEqualStrings("UserPromptSubmit", hooks_lib.Tag.user_prompt_submit.fileName());
    try std.testing.expectEqualStrings("Stop", hooks_lib.Tag.stop.fileName());
    try std.testing.expectEqualStrings("SessionStart", hooks_lib.Tag.session_start.fileName());
    try std.testing.expectEqualStrings("Notification", hooks_lib.Tag.notification.fileName());
    try std.testing.expectEqual(@as(?hooks_lib.Tag, .stop), hooks_lib.Tag.fromFileName("Stop"));
    try std.testing.expect(hooks_lib.Tag.fromFileName("PreCompact") == null);
    const hook = hooks_lib.Hook{
        .event = .stop,
        .id = "guard",
        .command = "/usr/bin/true",
        .if_broken = .@"continue",
    };
    try std.testing.expectEqual(@as(u32, 60), hook.timeout);
    try std.testing.expectEqual(hooks_lib.IfBroken.@"continue", hook.if_broken);
    try std.testing.expectEqualStrings("permission_prompt", @tagName(hooks_lib.NotificationKind.permission_prompt));
}

test "Cancel reports the flag it wraps" {
    var flag: std.atomic.Value(bool) = .init(false);
    const cancel: host.Cancel = .{ .flag = &flag };
    try std.testing.expect(!host.Cancel.none.requested());
    try std.testing.expect(!cancel.requested());
    flag.store(true, .seq_cst);
    try std.testing.expect(cancel.requested());
}

test "the trace step writers exist for the runner" {
    const writers = .{
        &steps.load,
        &steps.fire,
        &steps.match,
        &steps.trust,
        &steps.start,
        &steps.exit,
        &steps.answer,
        &steps.result,
        &steps.act,
        &steps.permission,
        &steps.tool_start,
        &steps.tool_end,
        &steps.model_request,
        &steps.question,
        &steps.turn_end,
    };
    try std.testing.expectEqual(@as(usize, 15), writers.len);
    _ = @typeInfo(steps.LoadState);
    _ = @typeInfo(steps.TrustState);
    _ = @typeInfo(steps.AnswerValue);
    _ = @typeInfo(steps.ResultValue);
    _ = @typeInfo(steps.Action);
    _ = @typeInfo(steps.PermissionResult);
    _ = @typeInfo(steps.PermissionBy);
    _ = &host.Hooks.notify;
    _ = &host.Hooks.listens;
    const event: host.Event = .{ .stop = .{ .continuation_active = false } };
    try std.testing.expectEqual(@as(std.meta.Tag(host.Event), .stop), std.meta.activeTag(event));
    const payload: host.Payload(.stop) = .{ .continuation_active = true };
    try std.testing.expect(payload.continuation_active);
    const tag: host.Tag = .notification;
    try std.testing.expectEqual(@as(host.Tag, .notification), tag);
    try std.testing.expect(!@hasField(host.Outcome(.stop), "deny"));
}

test "every broken cause has the exact text of behaviors.md" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { cause: hooks_lib.Cause, text: []const u8 }{
        .{ .cause = .{ .exit_code = .{ .code = 1 } }, .text = "it exited with code 1" },
        .{ .cause = .{ .exit_code = .{ .code = 2, .stderr_first_line = "boom\nsecond line" } }, .text = "it exited with code 2: boom" },
        .{ .cause = .{ .signal = 9 }, .text = "signal 9 stopped it" },
        .{ .cause = .{ .timeout = 1 }, .text = "it did not finish in 1 second" },
        .{ .cause = .{ .timeout = 10 }, .text = "it did not finish in 10 seconds" },
        .{ .cause = .not_one_object, .text = "its answer is not one JSON object" },
        .{ .cause = .empty_answer, .text = "its answer is empty" },
        .{ .cause = .{ .unknown_key = "foo" }, .text = "its answer has an unknown key \"foo\"" },
        .{ .cause = .{ .wrong_decision = "continue" }, .text = "its answer cannot be \"continue\" here" },
        .{ .cause = .no_reason, .text = "its answer has no reason" },
        .{ .cause = .not_utf8, .text = "its answer is not UTF-8 text" },
        .{ .cause = .too_large, .text = "it printed more than 1 MiB" },
        .{ .cause = .{ .missing_program = "/missing/prog" }, .text = "fx cannot find /missing/prog" },
        .{ .cause = .{ .not_executable = "/guard.sh" }, .text = "/guard.sh is not executable" },
    };
    for (cases) |case| {
        const text = try written(alloc, hooks_lib.messages.writeCause, .{case.cause});
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }

    const long_line: [250]u8 = @splat('x');
    const long_text = try written(alloc, hooks_lib.messages.writeCause, .{hooks_lib.Cause{ .exit_code = .{ .code = 2, .stderr_first_line = &long_line } }});
    defer alloc.free(long_text);
    const long_expected = try std.fmt.allocPrint(alloc, "it exited with code 2: {s}...", .{long_line[0..200]});
    defer alloc.free(long_expected);
    try std.testing.expectEqualStrings(long_expected, long_text);
}

test "broken, deny, and cut messages have the exact text of behaviors.md" {
    const alloc = std.testing.allocator;
    const exit_one: hooks_lib.Cause = .{ .exit_code = .{ .code = 1 } };

    const blocked = try written(alloc, hooks_lib.messages.writeHookBlocked, .{ "no-rm", "shell", exit_one });
    defer alloc.free(blocked);
    try std.testing.expectEqualStrings(
        "Hook no-rm broke, so fx blocked shell: it exited with code 1.\nTo continue without it, run: fx hook disable no-rm",
        blocked,
    );

    const prompt = try written(alloc, hooks_lib.messages.writePromptBlocked, .{ "prompt-guard", exit_one });
    defer alloc.free(prompt);
    try std.testing.expectEqualStrings(
        "Hook prompt-guard broke, so fx blocked your prompt: it exited with code 1.\nTo continue without it, run: fx hook disable prompt-guard",
        prompt,
    );

    const continued = try written(alloc, hooks_lib.messages.writeContinuedWithout, .{ "no-rm", hooks_lib.Cause{ .timeout = 1 } });
    defer alloc.free(continued);
    try std.testing.expectEqualStrings("Hook no-rm could not run and fx continued without it: it did not finish in 1 second", continued);

    const denied = try written(alloc, hooks_lib.messages.writeDenyTool, .{ "no-rm", "shell", "rm is not allowed here" });
    defer alloc.free(denied);
    try std.testing.expectEqualStrings("Hook no-rm blocked shell: rm is not allowed here", denied);

    const denied_prompt = try written(alloc, hooks_lib.messages.writeDenyPrompt, .{ "guard", "no prompts" });
    defer alloc.free(denied_prompt);
    try std.testing.expectEqualStrings("Hook guard blocked your prompt: no prompts", denied_prompt);

    const cut = try written(alloc, hooks_lib.messages.writeCutNotice, .{"big-context"});
    defer alloc.free(cut);
    try std.testing.expectEqualStrings("Hook big-context: its text was cut to 10,000 characters.", cut);
    try std.testing.expectEqualStrings("Fix the file, or turn hooks off: fx config unset experimental.hooks", hooks_lib.messages.fix_hint);
}

test "hook file problems and refusals have the exact text of behaviors.md" {
    const alloc = std.testing.allocator;
    const file_name = "~/.fx/hooks.json";

    const problem_cases = [_]struct { problem: hooks_lib.Problem, text: []const u8 }{
        .{
            .problem = .{ .place = .{ .event = "PreModelSwitch" }, .wrong = .unknown_event },
            .text = "~/.fx/hooks.json: fx has no event \"PreModelSwitch\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = "guard" } }, .wrong = .{ .unknown_key = "foo" } },
            .text = "~/.fx/hooks.json: hook \"guard\" has an unknown key \"foo\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = null } }, .wrong = .no_id },
            .text = "~/.fx/hooks.json: hook 2 of PreToolUse has no \"id\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = "guard" } }, .wrong = .no_command },
            .text = "~/.fx/hooks.json: hook \"guard\" has no \"command\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = null } }, .wrong = .{ .bad_id = "my guard" } },
            .text = "~/.fx/hooks.json: hook 2 of PreToolUse has the id \"my guard\", but an id has only letters, digits, \".\", \"_\", and \"-\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = "guard" } }, .wrong = .{ .nul_byte = "args" } },
            .text = "~/.fx/hooks.json: hook \"guard\" has a NUL byte in \"args\". This hook does not run.",
        },
        .{
            .problem = .{ .place = .{ .hook = .{ .event = "PreToolUse", .index = 2, .id = "guard" } }, .wrong = .{ .bad_timeout = "601" } },
            .text = "~/.fx/hooks.json: hook \"guard\" has a \"timeout\" of 601, but it must be from 1 to 600. This hook does not run.",
        },
    };
    for (problem_cases) |case| {
        const text = try written(alloc, hooks_lib.messages.writeProblem, .{ file_name, case.problem });
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }

    const refusals = [_]struct { refused: hooks_lib.Refusal, text: []const u8 }{
        .{ .refused = .{ .invalid_json = .{ .line = 5 } }, .text = "fx cannot read ~/.fx/hooks.json: line 5 is not valid JSON." },
        .{ .refused = .{ .duplicate_key = .{ .line = 4, .key = "id" } }, .text = "fx cannot read ~/.fx/hooks.json: line 4 has \"id\" twice." },
        .{ .refused = .{ .too_many_hooks = 257 }, .text = "fx cannot read ~/.fx/hooks.json: it has 257 hooks, and the limit is 256." },
        .{ .refused = .not_an_object, .text = "fx cannot read ~/.fx/hooks.json: the file must hold a JSON object." },
    };
    for (refusals) |case| {
        const text = try written(alloc, hooks_lib.messages.writeRefusal, .{ file_name, case.refused });
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }

    const old = try written(alloc, hooks_lib.messages.writeOldFormat, .{ file_name, "{\n  \"hooks\": {}\n}", &.{"PreCompact"} });
    defer alloc.free(old);
    try std.testing.expectEqualStrings(
        "fx cannot read ~/.fx/hooks.json: it has the old hook format, which fx does not support any more.\n" ++
            "The same hooks in the new format:\n{\n  \"hooks\": {}\n}\n" ++
            "fx has no event \"PreCompact\", so its hook is not in the new file.",
        old,
    );
}
