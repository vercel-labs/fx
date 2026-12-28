//! The front door of the host hooks module. Other code imports only this
//! file: it holds one `Hooks` for each fx process and the types its calls use.

const hooks_lib = @import("libfx_hooks");
const runner = @import("runner.zig");

pub const Tag = hooks_lib.Tag;
pub const Payload = hooks_lib.Payload;
pub const Event = hooks_lib.Event;
pub const Outcome = hooks_lib.Outcome;

pub const Scope = runner.Scope;
pub const Cancel = runner.Cancel;
pub const Check = runner.Check;
pub const Step = runner.Step;
pub const PermissionResult = runner.PermissionResult;
pub const PermissionBy = runner.PermissionBy;
pub const NoticeSink = runner.NoticeSink;
pub const Options = runner.Options;
pub const Hooks = runner.Hooks;
pub const commands = @import("commands.zig");
