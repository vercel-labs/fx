//! libfx's front door: the one public file over the engine.
//!
//! A host runs sessions through four names, `Engine`, `Session`, `Turn` and
//! `Event`. It fills `Socket` with what a turn needs from it, and it gives
//! libfx a `Store` for the session log. Each name here is today's owner, not
//! a copy, so no second type stands beside an old one. The libfx roots and
//! the fx host move onto these names one area at a time.

const std = @import("std");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
const agents = @import("../core/agents/agents.zig");
const orchestrator = @import("../core/agent/runtime/orchestrator.zig");
const turn_event = @import("../core/agent/runtime/turn_event.zig");
const deps = @import("../core/agent/runtime/deps.zig");
const session_adapter = @import("../core/session/session_adapter.zig");

/// Runs a session's turns on its own worker thread.
pub const Engine = worker_runtime.WorkerRuntime;

/// One conversation's own state: its session, worker, stream and prompts.
pub const Session = agents.Agent;

/// One turn of a session: the prompt in, the events out, until the turn ends.
pub const Turn = struct {
    pub const run = orchestrator.processAgentPrompt;
};

/// Everything a turn reports, through the socket's one emit.
pub const Event = turn_event.TurnEvent;

/// What a turn needs from its host: the model link, storage, permission
/// answers and tool calls.
pub const Socket = deps.AgentRuntimeDeps;

/// The session log's owner, one per process: its manager keeps one
/// append-only log per session.
pub const Store = session_adapter.Store;

test "the front door names today's owners" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Turn);
}
