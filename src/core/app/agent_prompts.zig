//! The prompts the person answers for one agent: the screen state of its
//! waits. The app holds them beside the agent, in `App.main_prompts` for main
//! and in each `ChildAgent`, so `Agent` holds no screen state (X131).

const std = @import("std");
const approval_prompt = @import("../../host/permissions/approval_prompt.zig");
const question_prompt = @import("../../host/agent/question_prompt.zig");
const wait_card = @import("../../host/agent/wait_card.zig");

/// One agent's prompts. Main loop only.
pub const AgentPrompts = struct {
    /// The permission request the agent waits on, as the footer or the
    /// approval screen shows it. Free it with `deinit`.
    approval: approval_prompt.ApprovalPrompt = .{},
    /// The question the agent asks the person, page by page. It owns its
    /// copy of the questions and answers: free it with `deinit`.
    question: question_prompt.QuestionPrompt = .{},
    /// The card a view shows for a wait only the person can continue, while
    /// the view holds it; empty on the subagent that waits.
    wait_card: wait_card.WaitCardPrompt = .{},
};

/// Whether `App`'s prompts have the field `name`. A test app without one
/// leaves out the code that reads it, as `agents.hasAgentField` does for an
/// agent's fields.
pub fn has(comptime App: type, comptime name: []const u8) bool {
    if (@hasDecl(App, "promptsOf")) return @hasField(@typeInfo(@typeInfo(@TypeOf(App.promptsOf)).@"fn".return_type.?).pointer.child, name);
    if (!@hasField(App, "main_prompts")) return false;
    return @hasField(@FieldType(App, "main_prompts"), name);
}

/// What `of` gives for an `AppPtr`: a pointer to its prompts, as constant as
/// the app.
fn Of(comptime AppPtr: type) type {
    const App = @typeInfo(AppPtr).pointer.child;
    if (@hasDecl(App, "promptsOf")) return @typeInfo(@TypeOf(App.promptsOf)).@"fn".return_type.?;
    const Prompts = @FieldType(App, "main_prompts");
    return if (@typeInfo(AppPtr).pointer.attrs.@"const") *const Prompts else *Prompts;
}

/// The prompts of `agent`, which `app` holds: main's own, or those of the
/// child agent that holds `agent`. A test app whose agents hold their own
/// names them with a `promptsOf` declaration.
pub fn of(app: anytype, agent: anytype) Of(@TypeOf(app)) {
    const App = @typeInfo(@TypeOf(app)).pointer.child;
    if (comptime @hasDecl(App, "promptsOf")) return app.promptsOf(agent);
    if (agent == &app.main_agent) return &app.main_prompts;
    if (comptime !@hasField(App, "child_agents")) {
        std.debug.panic("prompts of an agent that is not the app's main agent", .{});
    }
    const ChildAgent = @typeInfo(@typeInfo(@TypeOf(app.child_agents.items)).pointer.child).pointer.child;
    // Every agent the app runs is `main_agent` or the `agent` field of a
    // `ChildAgent`, which the app allocates and owns, so the view is the
    // app's own mutable child.
    const child: *ChildAgent = @alignCast(@fieldParentPtr("agent", @constCast(agent)));
    return &child.prompts;
}

test "an app finds main's prompts and each child's own" {
    const Child = struct { agent: u8 = 0, prompts: AgentPrompts = .{} };
    const TestApp = struct {
        main_agent: u8 = 0,
        main_prompts: AgentPrompts = .{},
        child_agents: std.ArrayList(*Child) = .empty,
    };
    var first: Child = .{};
    var second: Child = .{};
    var app: TestApp = .{};
    defer app.child_agents.deinit(std.testing.allocator);
    try app.child_agents.appendSlice(std.testing.allocator, &.{ &first, &second });

    try std.testing.expectEqual(&app.main_prompts, of(&app, &app.main_agent));
    try std.testing.expectEqual(&first.prompts, of(&app, &first.agent));
    try std.testing.expectEqual(&second.prompts, of(&app, &second.agent));
    const view: *const TestApp = &app;
    try std.testing.expectEqual(@as(*const AgentPrompts, &second.prompts), of(view, @as(*const u8, &second.agent)));

    of(&app, &second.agent).wait_card.active = true;
    try std.testing.expect(second.prompts.wait_card.isActive());
    try std.testing.expect(!first.prompts.wait_card.isActive());
    try std.testing.expect(!app.main_prompts.wait_card.isActive());
    try std.testing.expect(has(TestApp, "wait_card"));
    try std.testing.expect(has(TestApp, "question"));
    try std.testing.expect(has(TestApp, "approval"));
    try std.testing.expect(!has(TestApp, "missing"));
}
