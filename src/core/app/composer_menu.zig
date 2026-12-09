//! The one list of the menus that hold the composer (R1.8). While one is
//! open, the composer is its search box: typing filters it, the draft waits
//! aside, and its close gives the draft back. Which menu holds the composer
//! now is `Menus(App).active`, and every key a menu answers, and its close,
//! switches over `ComposerMenu`, so a menu added here without an answer for
//! each key fails to compile. The test "every composer menu answers every
//! key and closes" in `app_input_runtime.zig` walks each one.
//!
//! The fork menu, the sign-in picker, and a `$` skill list are not here: the
//! first two read no search, and the last searches with part of the draft.

const std = @import("std");
const agents = @import("../agents/agents.zig");

pub const ComposerMenu = enum {
    /// The agent list, which shows each agent it highlights. It covers every
    /// other surface, so it comes first.
    agents,
    /// `/settings`. Its Model row opens the model list inside it, which is
    /// the `model` menu too, so it comes before `model`.
    settings,
    /// `/model` and the Ctrl+P catalog.
    model,
    help,
    effort,
    usage,
    mcp,
    /// A typed `/skills`.
    skills,
    /// The session picker of the agent whose composer it is.
    sessions,
};

/// Menus a caller leaves open while it closes the others.
pub const ComposerMenuSet = std.EnumSet(ComposerMenu);

/// Help, `/effort`, `/usage`, and the agent list keep the draft they set
/// aside themselves; the others set it aside in the input runtime. The
/// sign-in picker opening and an agent switch close only the others
/// (`App.closeComposerMenusOf`): the agent list switches the agent it shows
/// while it stays open.
pub const own_draft_menus = ComposerMenuSet.initMany(&.{ .agents, .help, .effort, .usage });

pub fn Menus(comptime App: type) type {
    return struct {
        /// The menu that holds `agent`'s composer, the first open one in
        /// `ComposerMenu`'s order. `agent` is the agent on screen, of any
        /// runtime's agent type; an app without session pickers passes `{}`.
        /// `app` is an `*App` or a `*const App`.
        pub fn active(app: anytype, agent: anytype) ?ComposerMenu {
            for (std.enums.values(ComposerMenu)) |menu| {
                if (isOpen(app, agent, menu)) return menu;
            }
            return null;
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

        fn hasInputMenu(comptime field: []const u8) bool {
            return @hasField(App, "input_runtime") and @hasField(@FieldType(App, "input_runtime"), field);
        }
    };
}
