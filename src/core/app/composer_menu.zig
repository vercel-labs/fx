//! The one list of the menus that hold the composer, and the one order of
//! every surface the footer draws in its menu block (RULES A4).
//!
//! While a menu here is open, the composer is its search box: typing filters
//! it, the draft waits aside, and its close gives the draft back. Which menu
//! holds the composer now is `Menus(App).active`, and every key a menu
//! answers, and its close, switches over `ComposerMenu`, so a menu added here
//! without an answer for each key fails to compile. The test "every composer
//! menu answers every key and closes" in `app_input_runtime.zig` walks each
//! one.
//!
//! The fork menu, its question, the sign-in picker, and a `$` skill list are
//! not composer menus: the first three read no search, and the last searches
//! with part of the draft, not the whole composer. They still share the footer's menu
//! block, and `Surface` puts all of them in one order. The footer draws the
//! first open one (`src/ui/footer/surface_frame.zig`), and the keys go to
//! that same one (`Menus(App).top`), so what the screen shows is what the
//! keys act on. Ctrl+C and Ctrl+D switch over `Surface` for the one on top
//! (`ctrlCSurface` and `ctrlDSurface` in `app_input_runtime.zig`), so each
//! surface says whether they may reach a running turn behind it.

const std = @import("std");
const monitor = @import("../monitor/monitor.zig");
const agents = @import("../agents/agents.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");

/// The surfaces that share the footer's menu block, the one on top first.
/// The footer draws only the first open one, and the keys go to it.
pub const Surface = enum {
    /// `/fork`'s question whether the fork takes copies of the session's
    /// subagents (D97). It is a prompt, as a question or an approval is, so
    /// it covers the sign-in picker too until it is answered.
    fork_question,
    /// The sign-in picker. A request or a background step can open it over
    /// a menu that keeps its own draft (`own_draft_menus`), the fork menu's
    /// list, or a `$` skill list, and it covers them until it closes.
    sign_in,
    /// The agent list, which shows each agent it highlights. It covers every
    /// menu, and the prompts of the agent it shows.
    agents,
    /// `/settings`. Its Model row opens the model list inside it, which is
    /// the `model` menu too, so it comes before `model`.
    settings,
    mcp,
    monitors,
    help,
    /// The session picker of the agent whose composer it is.
    sessions,
    /// `/fork`'s list of prompts, before it asks its question.
    fork,
    /// `/model` and the Ctrl+P catalog.
    model,
    effort,
    usage,
    /// A typed `/skills`, and in the footer a `$` skill list too.
    skills,

    /// The composer menu this surface is, or null for the sign-in picker and
    /// the fork menu and its question.
    pub fn composerMenu(self: Surface) ?ComposerMenu {
        return switch (self) {
            .fork_question, .sign_in, .fork => null,
            inline else => |surface| @field(ComposerMenu, @tagName(surface)),
        };
    }
};

pub const SurfaceSet = std.EnumSet(Surface);

/// The surface on top of those `open`, which the footer draws and the keys
/// go to.
pub fn topOf(open: SurfaceSet) ?Surface {
    for (std.enums.values(Surface)) |surface| {
        if (open.contains(surface)) return surface;
    }
    return null;
}

/// What decides where the sign-in picker shows, which the footer draws and
/// the keys go to.
pub const SignInPicker = struct {
    open: bool,
    /// The Ctrl+O full transcript covers the whole screen, the footer with
    /// it.
    full_transcript_shows: bool,
    /// The provider flow's key field, which the composer column shows in
    /// place of the picker.
    key_in_composer: bool,
    turn_running: bool,
    /// The running turn waits for the person, so nothing is in flight: for
    /// the sign-in fx opened for it, or for an answer after another failure,
    /// which a switch from the picker ends
    /// (`app_auth_runtime.signInPickerShowsDuringTurn`).
    turn_waits_for_sign_in: bool,

    pub const Place = enum {
        hidden,
        /// The footer's menu block, as the surface `sign_in`.
        menu_block,
        /// The composer column, which shows the key field.
        composer,
    };

    /// The key field shows under a running turn too: a hidden subagent's
    /// key prompt opens it while main's turn runs. The picker waits unseen
    /// while a turn runs that does not wait for it, since that turn keeps
    /// its credential.
    pub fn place(self: SignInPicker) Place {
        if (!self.open or self.full_transcript_shows) return .hidden;
        if (self.key_in_composer) return .composer;
        if (self.turn_running and !self.turn_waits_for_sign_in) return .hidden;
        return .menu_block;
    }
};

/// The menus that hold the composer, in `Surface`'s order.
pub const ComposerMenu = enum {
    agents,
    settings,
    mcp,
    monitors,
    help,
    sessions,
    model,
    effort,
    usage,
    skills,
};

comptime {
    // `Menus.active` takes the first open menu in this order, so it must be
    // `Surface`'s order.
    var next: usize = 0;
    for (std.enums.values(Surface)) |surface| {
        const menu = surface.composerMenu() orelse continue;
        if (@backingInt(menu) != next) @compileError("ComposerMenu must follow Surface's order");
        next += 1;
    }
    if (next != std.enums.values(ComposerMenu).len) @compileError("every ComposerMenu must be a Surface");
}

/// Menus a caller leaves open while it closes the others.
pub const ComposerMenuSet = std.EnumSet(ComposerMenu);

/// Help, `/effort`, `/usage`, and the agent list keep the draft they set
/// aside themselves; the others set it aside in the input runtime. The
/// sign-in picker opening closes only the others
/// (`App.closeComposerMenusOf`), and it covers these until it closes.
pub const own_draft_menus = ComposerMenuSet.initMany(&.{ .agents, .help, .effort, .usage });

/// An agent switch closes every other menu, help, `/effort`, and `/usage`
/// too, so each gives its draft back to the agent that leaves
/// (`App.closeFooterMenusForSwitch`): the agent list switches the agent it
/// shows while it stays open.
pub const agent_switch_keeps = ComposerMenuSet.initOne(.agents);

pub fn Menus(comptime App: type) type {
    return struct {
        /// The menu that holds `agent`'s composer, the first open one in
        /// `ComposerMenu`'s order. `agent` is the agent on screen, of any
        /// runtime's agent type; an app without session pickers passes `{}`.
        /// `app` is an `*App` or a `*const App`. A surface that is no
        /// composer menu can cover it (`top`).
        pub fn active(app: anytype, agent: anytype) ?ComposerMenu {
            for (std.enums.values(ComposerMenu)) |menu| {
                if (isOpen(app, agent, menu)) return menu;
            }
            return null;
        }

        /// The surface on top of the footer's menu block, which takes the
        /// keys: the one the footer draws.
        pub fn top(app: *App, agent: anytype) ?Surface {
            return topOf(openSurfaces(app, agent));
        }

        /// Every surface open in `agent`'s footer menu block: `/fork`'s
        /// question, the sign-in picker, and the menus that show over the
        /// composer or borrow it. An approval, a question, and a wait card
        /// are not surfaces here.
        pub fn openSurfaces(app: *App, agent: anytype) SurfaceSet {
            var open = SurfaceSet.empty;
            for (std.enums.values(Surface)) |surface| {
                open.setPresent(surface, surfaceOpen(app, agent, surface));
            }
            return open;
        }

        /// The menu that holds the composer when it is also on top, so it
        /// takes the keys. Null under the sign-in picker or the fork menu or
        /// its question.
        pub fn keyMenu(app: *App, agent: anytype) ?ComposerMenu {
            const surface = top(app, agent) orelse return null;
            return surface.composerMenu();
        }

        /// Whether the sign-in picker is on top, so it takes the keys.
        pub fn signInOnTop(app: *App, agent: anytype) bool {
            return top(app, agent) == .sign_in;
        }

        pub fn isOpen(app: anytype, agent: anytype, menu: ComposerMenu) bool {
            return switch (menu) {
                .agents => if (comptime @hasField(App, "instances")) app.instances.agents_menu.open else false,
                .settings => if (comptime hasInputMenu("settings_menu")) app.input_runtime.settings_menu.active else false,
                .model => if (comptime @hasField(App, "model_cache")) app.model_cache.menu.active else false,
                .help => if (comptime hasInputMenu("help_menu")) app.input_runtime.help_menu.active else false,
                .effort => if (comptime hasInputMenu("effort_menu")) app.input_runtime.effort_menu.active else false,
                .usage => if (comptime hasInputMenu("usage_menu")) app.input_runtime.usage_menu.active else false,
                .mcp => if (comptime @hasField(App, "mcp") and @hasDecl(@TypeOf(app.mcp), "hostMenuActive"))
                    app.mcp.hostMenuActive()
                else
                    false,
                .monitors => if (comptime monitor.supported and @hasField(App, "monitor_menu"))
                    app.monitor_menu.active
                else
                    false,
                .skills => if (comptime @hasField(App, "skills") and @hasField(@FieldType(App, "skills"), "menu"))
                    app.skills.menu.active and !app.skills.menu.origin.isMention()
                else
                    false,
                .sessions => if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.session_picker.active
                else
                    false,
            };
        }

        fn surfaceOpen(app: *App, agent: anytype, surface: Surface) bool {
            return switch (surface) {
                .sign_in => signInPlace(app, agent) == .menu_block,
                .fork_question => if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.fork_menu.asking()
                else
                    false,
                .fork => if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.fork_menu.active() and !agent.session_persistence.fork_menu.asking()
                else
                    false,
                inline else => |menu_surface| isOpen(app, agent, comptime menu_surface.composerMenu().?),
            };
        }

        /// Where the sign-in picker or its key field shows on `agent`'s
        /// screen, as the footer reads it (`surface_frame`).
        pub fn signInPlace(app: *App, agent: anytype) SignInPicker.Place {
            if (comptime !@hasField(App, "auth") or !@hasDecl(@FieldType(App, "auth"), "pickerView")) return .hidden;
            const view = app.auth.pickerView();
            const View = @TypeOf(view);
            const picker: SignInPicker = .{
                .open = view.active,
                .full_transcript_shows = if (comptime @hasField(App, "terminal") and @hasDecl(@FieldType(App, "terminal"), "fullTranscriptScreenActive"))
                    app.terminal.fullTranscriptScreenActive()
                else
                    false,
                .key_in_composer = if (comptime @hasField(View, "api_key_inline"))
                    view.stage == .api_key and view.api_key_inline
                else
                    false,
                .turn_running = if (comptime agents.hasAgentField(App, "stream")) agent.stream.active else false,
                .turn_waits_for_sign_in = app_auth_runtime.Runtime(App).signInPickerShowsDuringTurn(app, agent),
            };
            return picker.place();
        }

        fn hasInputMenu(comptime field: []const u8) bool {
            return @hasField(App, "input_runtime") and @hasField(@FieldType(App, "input_runtime"), field);
        }
    };
}

test "the surface on top is the first open one in Surface's order" {
    try std.testing.expectEqual(@as(?Surface, null), topOf(.empty));
    // Every pair: the one declared first is on top, whichever opened first.
    for (std.enums.values(Surface), 0..) |upper, upper_index| {
        for (std.enums.values(Surface)[upper_index + 1 ..]) |lower| {
            try std.testing.expectEqual(@as(?Surface, upper), topOf(.initMany(&.{ upper, lower })));
            try std.testing.expectEqual(@as(?Surface, upper), topOf(.initMany(&.{ lower, upper })));
        }
    }
}

test "the sign-in picker takes the menu block unless the composer shows its key field or a turn runs that does not wait for it" {
    const closed: SignInPicker = .{ .open = false, .full_transcript_shows = false, .key_in_composer = false, .turn_running = false, .turn_waits_for_sign_in = false };
    try std.testing.expectEqual(SignInPicker.Place.hidden, closed.place());
    var open = closed;
    open.open = true;
    try std.testing.expectEqual(SignInPicker.Place.menu_block, open.place());
    var key_field = open;
    key_field.key_in_composer = true;
    try std.testing.expectEqual(SignInPicker.Place.composer, key_field.place());
    var in_turn = open;
    in_turn.turn_running = true;
    try std.testing.expectEqual(SignInPicker.Place.hidden, in_turn.place());
    in_turn.turn_waits_for_sign_in = true;
    try std.testing.expectEqual(SignInPicker.Place.menu_block, in_turn.place());
    // The key field takes the keys under any turn, so it shows there.
    key_field.turn_running = true;
    try std.testing.expectEqual(SignInPicker.Place.composer, key_field.place());
}

test "the full transcript hides the sign-in picker and its key field" {
    for ([_]bool{ false, true }) |key_in_composer| {
        for ([_]bool{ false, true }) |turn_waits_for_sign_in| {
            const picker: SignInPicker = .{
                .open = true,
                .full_transcript_shows = true,
                .key_in_composer = key_in_composer,
                .turn_running = turn_waits_for_sign_in,
                .turn_waits_for_sign_in = turn_waits_for_sign_in,
            };
            try std.testing.expectEqual(SignInPicker.Place.hidden, picker.place());
        }
    }
}
