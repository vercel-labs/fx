//! Never compiles, on purpose. `zig build check-single-threaded-watcher`
//! builds this file single-threaded and expects the refusal in
//! `spawn_gateway_cancel_watcher` (src/gateway/client.zig): a gateway
//! request's cancel watcher runs beside the request, so a single-threaded
//! build must not reach it.
const client = @import("gateway/client.zig");

comptime {
    _ = &client.ConnectionWatch.start;
}
