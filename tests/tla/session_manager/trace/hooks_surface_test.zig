const std = @import("std");
const sm = @import("session_manager");

// Pins the `-Dhooks=true` surface that the standalone trace driver and crash
// matrix outside this repository (`tests/tla/session_manager/trace/README.md`)
// import through `@import("session_manager")`. This lives in an external
// module so same-file visibility inside `src/core/session_manager/` cannot
// hide a dropped `pub`.
test "external hooks consumer sees every driver symbol" {
    const hooks = sm.hooks;

    // `api.zig`: `hooks`, all 8 members, and manager hook entry points.
    comptime {
        std.debug.assert(@hasDecl(sm, "hooks"));
        std.debug.assert(@hasDecl(sm.Manager, "setTracing"));
        std.debug.assert(@hasDecl(sm.Manager, "setFault"));
        std.debug.assert(@hasDecl(hooks, "Fault"));
        std.debug.assert(@hasDecl(hooks, "flipBit"));
        std.debug.assert(@hasDecl(hooks, "Dir"));
        std.debug.assert(@hasDecl(hooks, "Recorder"));
        std.debug.assert(@hasDecl(hooks, "trace"));
        std.debug.assert(@hasDecl(hooks, "session"));
        std.debug.assert(@hasDecl(hooks, "log"));
        std.debug.assert(@hasDecl(hooks, "schema"));

        // `storage_fault.zig`
        std.debug.assert(@hasDecl(hooks.Fault, "WritePlan"));
        std.debug.assert(@hasDecl(hooks.Fault, "isNamePending"));

        // `trace.zig`
        std.debug.assert(@hasDecl(hooks.trace.Trace, "append"));
        std.debug.assert(@hasDecl(hooks.trace.Trace, "createAt"));
        std.debug.assert(@hasDecl(hooks.trace.SessionLogTracer, "Status"));
        std.debug.assert(@hasDecl(hooks.trace.TurnTraces, "pathFor"));
        std.debug.assert(@hasDecl(hooks.trace.TurnTraces, "adoptAfterKill"));

        // `log.zig`
        std.debug.assert(@hasDecl(hooks.log, "Hook"));
        std.debug.assert(@hasDecl(hooks.log.Log, "sync"));

        // `fold.zig`: deleted helper must not come back.
        std.debug.assert(!@hasDecl(sm.State, "setting"));
    }

    // Touch each symbol by value/type so direct external lookup is also checked.
    _ = &sm.Manager.setTracing;
    _ = &sm.Manager.setFault;
    _ = hooks.Fault;
    _ = &hooks.flipBit;
    _ = hooks.Dir;
    _ = hooks.Recorder;
    _ = hooks.trace;
    _ = hooks.session;
    _ = hooks.log;
    _ = hooks.schema;
    _ = hooks.Fault.WritePlan;
    _ = &hooks.Fault.isNamePending;
    _ = &hooks.trace.Trace.append;
    _ = &hooks.trace.Trace.createAt;
    _ = hooks.trace.SessionLogTracer.Status;
    _ = &hooks.trace.TurnTraces.pathFor;
    _ = &hooks.trace.TurnTraces.adoptAfterKill;
    _ = hooks.log.Hook;
    _ = &hooks.log.Log.sync;
}
