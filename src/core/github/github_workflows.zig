const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const git_context = @import("git_context.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ConversationLanguage = types.ConversationLanguage;

pub const Workflow = enum {
    pull_request,
    issue,
};

const PromptSnapshot = struct {
    in_git_repo: bool,
    text: []const u8,
};

pub fn buildPrompt(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8) ![]u8 {
    const snapshot = try git_context.snapshot(alloc);
    defer snapshot.deinit(alloc);
    return buildPromptFromSnapshot(alloc, workflow, language, context, .{
        .in_git_repo = snapshot.in_git_repo,
        .text = snapshot.text,
    });
}

fn buildPromptFromSnapshot(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8, snapshot: PromptSnapshot) ![]u8 {
    _ = language;
    const trimmed = std.mem.trim(u8, context, " \t\r\n");
    if (workflow == .pull_request and !snapshot.in_git_repo) return error.NotGitRepository;
    return buildDraftPrompt(alloc, workflow, trimmed, snapshot.text);
}

fn buildDraftPrompt(
    alloc: Allocator,
    workflow: Workflow,
    context: []const u8,
    snapshot_text: []const u8,
) ![]u8 {
    const opener: []const u8 = switch (workflow) {
        .pull_request => "pull request for the current branch",
        .issue => "issue from the current context",
    };
    const inspect: []const u8 = switch (workflow) {
        .pull_request => "read relevant files",
        .issue => "inspect relevant files, errors, or logs",
    };
    const sections: []const u8 = switch (workflow) {
        .pull_request => "'## Summary' and '## Testing'",
        .issue => "'## Summary', '## Steps to Reproduce', '## Expected', and '## Actual'",
    };
    const target: []const u8 = switch (workflow) {
        .pull_request => "PR",
        .issue => "issue",
    };
    const ctx_prefix: []const u8 = if (context.len > 0) " Additional context: " else "";
    const ctx_suffix: []const u8 = if (context.len > 0) "." else "";
    return fmt_rt.allocPrint(
        alloc,
        "Draft a GitHub {s}. Reply in the same natural language as the current session.{s}{s}{s} Use this prepared git snapshot first and avoid shell commands unless they are truly necessary:\n\n{s}\n\nIf you need more context, {s}. Return only: a plain-text title line without Markdown, a blank line, then a GitHub-flavored Markdown body with sections {s}. Do not create the {s} with gh or publish anything unless I explicitly ask you to.",
        .{ opener, ctx_prefix, context, ctx_suffix, snapshot_text, inspect, sections, target },
    );
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) == null);
}

test "build pull request prompt includes additional context" {
    const prompt = buildPrompt(std.testing.allocator, .pull_request, ConversationLanguage.default(), "ready for review") catch |err| switch (err) {
        error.NotGitRepository => return,
        else => return err,
    };
    defer std.testing.allocator.free(prompt);

    try expectContains(prompt, "ready for review");
    try expectContains(prompt, "## Summary");
}

test "build issue prompt defaults cleanly without context" {
    const prompt = try buildPrompt(std.testing.allocator, .issue, ConversationLanguage.default(), "");
    defer std.testing.allocator.free(prompt);

    try expectContains(prompt, "GitHub issue");
    try expectContains(prompt, "## Steps to Reproduce");
}

test "pull request prompt preserves active context and section contract" {
    const prompt = try buildPromptFromSnapshot(std.testing.allocator, .pull_request, ConversationLanguage.literal("es"), " ready for review \n", .{
        .in_git_repo = true,
        .text = "Git snapshot\nBranch: feature\n",
    });
    defer std.testing.allocator.free(prompt);

    try expectContains(prompt, "Additional context: ready for review.");
    try expectContains(prompt, "Git snapshot\nBranch: feature\n");
    try expectContains(prompt, "## Summary");
    try expectContains(prompt, "## Testing");
    try expectNotContains(prompt, "## Steps to Reproduce");
    try expectContains(prompt, "Do not create the PR with gh or publish anything unless I explicitly ask you to.");
}

test "pull request prompt requires a git repository" {
    try std.testing.expectError(error.NotGitRepository, buildPromptFromSnapshot(std.testing.allocator, .pull_request, ConversationLanguage.default(), "", .{
        .in_git_repo = false,
        .text = "Git snapshot\nBranch: unavailable\n",
    }));
}

test "issue prompt works outside git and omits empty context clause" {
    const prompt = try buildPromptFromSnapshot(std.testing.allocator, .issue, ConversationLanguage.default(), " \t\r\n", .{
        .in_git_repo = false,
        .text = "Git snapshot\nBranch: unavailable\n",
    });
    defer std.testing.allocator.free(prompt);

    try expectContains(prompt, "Draft a GitHub issue from the current context.");
    try expectContains(prompt, "Git snapshot\nBranch: unavailable\n");
    try expectContains(prompt, "## Summary");
    try expectContains(prompt, "## Steps to Reproduce");
    try expectContains(prompt, "## Expected");
    try expectContains(prompt, "## Actual");
    try expectNotContains(prompt, "Additional context:");
    try expectContains(prompt, "Do not create the issue with gh or publish anything unless I explicitly ask you to.");
}

test "every draft prompt asks for a plain-text title line" {
    for ([_]Workflow{ .pull_request, .issue }) |workflow| {
        for ([_][]const u8{ "", "ready for review" }) |context| {
            const prompt = try buildPromptFromSnapshot(std.testing.allocator, workflow, ConversationLanguage.default(), context, .{
                .in_git_repo = true,
                .text = "Git snapshot\nBranch: feature\n",
            });
            defer std.testing.allocator.free(prompt);

            try expectContains(prompt, "Return only: a plain-text title line without Markdown, a blank line, then");
        }
    }
}
