//! fx's side of the hooks engine: the host it runs on, and later the loaded
//! hook files and the calls from each fx event. Outside code imports only this file.

const process_group = @import("../shared/process_group.zig");

pub const trust = @import("trust.zig");
pub const loader = @import("loader.zig");
pub const folder_trust = @import("folder_trust.zig");
pub const Runtime = @import("runtime.zig").Runtime;
/// The hook files whose hooks do not run here, as the notices name them.
pub const Held = @import("runtime.zig").Held;
pub const TraceSnapshot = @import("runtime.zig").TraceSnapshot;
pub const copyEvent = @import("runtime.zig").copyEvent;
pub const logPath = @import("runtime.zig").logPath;
pub const oldLogPath = @import("runtime.zig").oldLogPath;
/// Identifies the runtime that started a hook process group; 0 belongs to none.
pub const Owner = process_group.Owner;
/// Stops every hook process group still live. A signal handler may call it (R3.9).
pub const killLiveGroups = process_group.killTurnChildren;
/// Stops the hook process groups owned by one runtime. A signal handler may call it (R3.9).
pub const killOwnedGroups = process_group.killOwned;
/// Stops the hook groups when a CLI surface ends by a signal, and gives the signal dispositions back after.
pub const installExitSignals = @import("exit_signals.zig").installExitSignals;
pub const restoreExitSignals = @import("exit_signals.zig").restoreExitSignals;
pub const surface_exit_signals = @import("exit_signals.zig").surface_signals;
pub const exitBySignal = @import("exit_signals.zig").exitBySignal;

test {
    _ = @import("exit_signals.zig");
    _ = @import("process.zig");
    _ = @import("native.zig");
    _ = @import("trust.zig");
    _ = @import("loader.zig");
    _ = @import("folder_trust.zig");
    _ = @import("runtime.zig");
}
