//! libfx's front door: the one public file over the engine.
//!
//! A host runs sessions through three names, `Engine`, `Turn` and `Event`;
//! `Session` comes when a session type holds no screen state (X131). It
//! fills `Socket` with what a turn needs from it, and it gives libfx a
//! `Store` for the session log. Each name here is today's owner, not a copy,
//! so no second type stands beside an old one. The libfx roots and the fx
//! host move onto these names one area at a time.

const std = @import("std");
pub const worker_runtime = @import("agent/agent.zig").worker_runtime;
const orchestrator = @import("agent/agent.zig").runtime_orchestrator;
const turn_event = @import("agent/agent.zig").runtime_turn_event;
pub const agent_deps = @import("agent/agent.zig").runtime_deps;

/// Runs a session's turns on its own worker thread.
pub const Engine = worker_runtime.WorkerRuntime;

/// One turn of a session: the prompt in, the events out, until the turn ends.
pub const Turn = struct {
    pub const run = orchestrator.processAgentPrompt;
};

/// Everything a turn reports, through the socket's one emit.
pub const Event = turn_event.TurnEvent;

/// What a turn needs from its host: the model link, storage, permission
/// answers and tool calls.
pub const Socket = agent_deps.AgentRuntimeDeps;

/// The status a turn shows while its request waits, retries, asks or stops.
pub const route_recovery_status = @import("agent/agent.zig").route_recovery_status;
pub const RouteRecoveryStatus = route_recovery_status.RouteRecoveryStatus;
pub const RouteRecoveryStatusTone = route_recovery_status.RouteRecoveryStatusTone;

/// `expectSameSocket`, which tests two sockets alike.
pub const socket = @import("socket.zig");

/// The session log's owner, one per process: its manager keeps one
/// append-only log per session.
pub const Store = session_adapter.Store;

// Engine modules the libfx roots use today; later slices replace them with the API names above.
pub const gateway_provider = @import("../core/gateway/gateway_provider.zig");
pub const provider_set = @import("../core/gateway/provider_set.zig");
pub const stream_provider = @import("agent/agent.zig").stream_provider;
pub const agent_steps = model.agent_steps;
pub const host = @import("host/host.zig");
/// The workspace socket's types: the folders a session may act in and the
/// context contract.
pub const workspace = @import("workspace/workspace.zig");
/// Agent profiles: a profile's type, its rules and its parse. The host reads
/// the profile files and gives the engine a loaded profile.
pub const profiles = @import("profiles/profiles.zig");
/// The model tables: providers and models, their limits and capabilities,
/// how images reach them, and custom model connections.
pub const model = @import("model/model.zig");
/// What a running turn shows while it works: activity, clocks and the
/// compaction row.
pub const activity = @import("activity/activity.zig");
/// The engine's image data: limits, media types, dimensions and the images
/// a tool result carries.
pub const images = @import("images/images.zig");
pub const secret = @import("../core/auth/secret.zig");
pub const host_attachments = @import("host/host.zig").host_attachments;
pub const agent_checkpoint = @import("agent/agent.zig").runtime_checkpoint;
/// The `/trace` records the engine writes, and the process-wide sink a host
/// installs once for them.
pub const trace_sink = @import("agent/agent.zig").runtime_trace_records;
pub const io_mod = @import("shared").io;
pub const http_config = @import("mcp/mcp.zig").http_config;
pub const openai_codex = @import("../gateway/openai_codex.zig");
pub const google_gemini = @import("../gateway/google_gemini.zig");
pub const configured_provider = model.configured_provider;
pub const provider_catalog = @import("../core/auth/provider_catalog.zig");
pub const model_provider = model.model_provider;
pub const oauth_transport = @import("../core/auth/oauth_transport.zig");
pub const model_catalog = @import("../core/gateway/model_catalog.zig");
pub const output_contracts = @import("../core/output/output_contracts.zig");
pub const vercel_model_policy = @import("../gateway/vercel_model_policy.zig");
// The engine files and build options src/protocol/libfx/ reaches; later slices replace them with API names.
pub const build_options = @import("build_options");
pub const debug_trace = @import("shared").debug_trace;
pub const text_utils = @import("shared").text_utils;
pub const steering_limits = @import("shared").steering_limits;
pub const types = @import("shared").types;
pub const json_decode = @import("shared").json_decode;
pub const json_depth = @import("shared").json_depth;
pub const local_time = @import("shared").local_time;
pub const hold_marker = @import("shared").hold_marker;
pub const host_target = @import("shared").target;
pub const command_contract = @import("../core/execution/command_contract.zig");
pub const catalog_state = @import("mcp/mcp.zig").catalog_state;
pub const tool_dispatch = @import("tools/tools.zig").tool_dispatch;
pub const tool_presentation = @import("tools/tools.zig").tool_presentation;
pub const tool_result_errors = @import("tools/tools.zig").tool_result_errors;
pub const toolbox = @import("tools/tools.zig").toolbox;
pub const observation = @import("agent/agent.zig").runtime_observation;
pub const journal = @import("agent/agent.zig").runtime_journal;
pub const execution_memory = @import("agent/agent.zig").execution_memory;
pub const continuation = @import("continuation/continuation.zig");
pub const quiesce = @import("quiesce/quiesce.zig");
pub const session = @import("session/session.zig");
pub const session_codec = @import("session/session.zig").session_codec;
pub const session_adapter = @import("session/session.zig").session_adapter;
pub const context_limits = model.context_limits;
pub const model_tool_schema = @import("tools/tools.zig").model_tool_schema;
pub const agent_runtime = @import("agent/agent.zig").agent_runtime;
pub const display_width = @import("shared").display_width;
pub const compaction_activity = activity.compaction_activity;
pub const command_output_content = @import("tools/tools.zig").command_output_content;
pub const file_mutation_contract = @import("tools/tools.zig").file_mutation_contract;
pub const activity_status = activity.activity_status;
pub const auth_runtime = @import("../core/auth/auth_runtime.zig");
pub const agent_frame = @import("shared").agent_frame;
pub const recovery_prompt = @import("shared").recovery_prompt;
pub const model_capabilities = model.model_capabilities;
pub const mode_registry = @import("modes/modes.zig").mode_registry;

// The engine areas the host (src/main.zig, src/core/app/, src/core/cli/) reaches through
// these names (plan row L16); scripts/check_libfx_boundary.py closes each area as it lands.
pub const compactor = @import("compactor/compactor.zig");
pub const skill_runtime = @import("skills/skills.zig").skill_runtime;
pub const skill_contract = @import("skills/skills.zig").skill_contract;
pub const skill_loading = @import("skills/skills.zig").skill_loading;
pub const skill_invocation = @import("skills/skills.zig").skill_invocation;
pub const skill_commands = @import("skills/skills.zig").skill_commands;
pub const mcp_access_policy = @import("mcp/mcp.zig").access_policy;
pub const mcp_elicitation = @import("mcp/mcp.zig").elicitation;
pub const mcp_elicitation_interaction = @import("mcp/mcp.zig").elicitation_interaction;
pub const mcp_health = @import("mcp/mcp.zig").health;
pub const mcp_contract = @import("mcp/mcp.zig").mcp_contract;
pub const mcp_operation_control = @import("../host/mcp/operation_control.zig");
pub const mcp_project_config = @import("mcp/mcp.zig").project_config;
pub const mcp_tool_lookup = @import("mcp/mcp.zig").tool_lookup;
pub const mcp_tool_result = @import("mcp/mcp.zig").tool_result;
pub const mcp_tool_search = @import("mcp/mcp.zig").tool_search;
pub const mcp_workspace_config = @import("mcp/mcp.zig").workspace_config;
pub const subagent_agent_adapter = @import("../host/subagent/agent_adapter.zig");
pub const subagent_approval_registry = @import("subagent/subagent.zig").approval_registry;
pub const subagent_authority = @import("subagent/subagent.zig").authority;
pub const subagent_child_state = @import("subagent/subagent.zig").child_state;
pub const subagent_delivery_test_controls = @import("../host/subagent/delivery_test_controls.zig");
pub const subagent_domain = @import("subagent/subagent.zig").domain;
pub const subagent_execution = @import("subagent/subagent.zig").execution;
pub const subagent_managed_owner = @import("subagent/subagent.zig").managed_owner;
pub const subagent_model_contract = @import("subagent/subagent.zig").model_contract;
pub const subagent_reports = @import("subagent/subagent.zig").reports;
pub const subagent_tool_host = @import("../host/subagent/tool_host.zig");
pub const subagent_usage_ledger = @import("subagent/subagent.zig").usage_ledger;
pub const captured_command = @import("tools/tools.zig").captured_command;
pub const model_request_budget = @import("tools/tools.zig").model_request_budget;
pub const shell_result_notice = @import("tools/tools.zig").shell_result_notice;
pub const tool_args = @import("tools/tools.zig").tool_args;
pub const tool_mcp_runtime = @import("tools/tools.zig").tool_mcp_runtime;
pub const tool_projection = @import("tools/tools.zig").tool_projection;
pub const tool_result_limits = @import("tools/tools.zig").tool_result_limits;
pub const tool_runtime = @import("../host/tools/tool_runtime.zig");
pub const tool_set = @import("tools/tools.zig").tool_set;
pub const tool_specs = @import("tools/tools.zig").tool_specs;
pub const web_fetch_runtime = @import("../host/tools/web_fetch_runtime.zig");
pub const web_search_contract = @import("../host/tools/web_search_contract.zig");
pub const web_search_policy = @import("../host/tools/web_search_policy.zig");
pub const web_search_runtime = @import("../host/tools/web_search_runtime.zig");
pub const command_admission = @import("permissions/permissions.zig").command_admission;
pub const direct_command = @import("permissions/permissions.zig").direct_command;
pub const permission_gate = @import("permissions/permissions.zig").permission_gate;
pub const permission_request = @import("permissions/permissions.zig").permission_request;
pub const permissions = @import("permissions/permissions.zig");
pub const review_record = @import("permissions/permissions.zig").review_record;
pub const session_permission_state = @import("permissions/permissions.zig").session_permission_state;
pub const agent_execution_memory = @import("agent/agent.zig").runtime_execution_memory;
pub const agent_lifecycle = @import("agent/agent.zig").runtime_lifecycle;
pub const agent_tool_admission = @import("agent/agent.zig").runtime_tool_admission;
pub const agent_tool_presentation = @import("agent/agent.zig").runtime_tool_presentation;
pub const assistant_stream = @import("agent/agent.zig").runtime_assistant_stream;
pub const reply_renderer = @import("agent/agent.zig").runtime_reply_renderer;
pub const cache_warmer = @import("agent/agent.zig").runtime_cache_warmer;
pub const effort_anchor = @import("agent/agent.zig").runtime_effort_anchor;
pub const prompt_context = @import("agent/agent.zig").runtime_prompt_context;
pub const question_answer = @import("agent/agent.zig").question_answer;
pub const request_recovery = @import("agent/agent.zig").runtime_request_recovery;

/// SIGHUP, SIGTERM, or a terminal that hangs up: saves every model request
/// in flight, in every session of the process, marked as a clean close, so
/// the next launch resumes it without counting a crash
/// (`tests/tla/recovery/Resume.tla` NoFalseCrashQuestion). Returns how many
/// records it wrote.
pub const closeActiveRequests = request_recovery.RequestRecovery.closeActive;
pub const runtime_context = @import("agent/agent.zig").runtime_runtime_context;
pub const tool_preparation = @import("agent/agent.zig").tool_preparation;
/// A typed file change as the host prepares it (`Socket.prepare_file_mutation`).
pub const file_mutation_preparation = @import("agent/agent.zig").file_mutation_preparation;
/// Which text counts as the root user's request when the host's reviewer
/// judges an action (`trusted_root_context`).
pub const auto_classifier_context = @import("agent/agent.zig").runtime_auto_classifier_context;
pub const user_hooks = @import("agent/agent.zig").runtime_user_hooks;
/// Test helpers for turns; only test code uses it.
pub const agent_test_support = @import("agent/agent.zig").runtime_tests_support;
pub const command_replay_store = @import("session/session.zig").command_replay_store;
pub const js_host_session_store = @import("session/session.zig").js_host_session_store;
pub const result_store = @import("session/session.zig").result_store;
pub const session_catalog = @import("session/session.zig").session_catalog;
pub const session_catalog_cache = @import("session/session.zig").session_catalog_cache;
pub const session_child_store = @import("session/session.zig").session_child_store;
pub const session_display_metadata = @import("session/session.zig").session_display_metadata;
pub const session_json = @import("session/session.zig").session_json;
pub const session_layout = @import("session/session.zig").session_layout;
pub const session_log = @import("session/session.zig").session_log;
pub const session_persistence = @import("session/session.zig").session_persistence;
pub const session_store = @import("session/session.zig").session_store;
pub const session_summary_codec = @import("session/session.zig").session_summary_codec;
pub const session_title_generation = @import("session/session.zig").session_title_generation;
pub const submission_state = @import("session/session.zig").submission_state;
pub const v1_conversion = @import("session/session.zig").v1_conversion;
pub const web_fetch_artifacts = @import("session/session.zig").web_fetch_artifacts;

test "the front door names today's owners" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Turn);
}
