//! libfx's front door: the one public file over the engine.
//!
//! A host runs sessions through four names, `Engine`, `Session`, `Turn` and
//! `Event`. It fills `Socket` with what a turn needs from it, and it gives
//! libfx a `Store` for the session log. Each name here is today's owner, not
//! a copy, so no second type stands beside an old one. The libfx roots and
//! the fx host move onto these names one area at a time.

const std = @import("std");
pub const worker_runtime = @import("../core/agent/worker_runtime.zig");
const agents = @import("../core/agents/agents.zig");
const orchestrator = @import("../core/agent/runtime/orchestrator.zig");
const turn_event = @import("../core/agent/runtime/turn_event.zig");
pub const agent_deps = @import("../core/agent/runtime/deps.zig");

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
pub const Socket = agent_deps.AgentRuntimeDeps;

/// `expectSameSocket`, which tests two sockets alike.
pub const socket = @import("socket.zig");

/// The session log's owner, one per process: its manager keeps one
/// append-only log per session.
pub const Store = session_adapter.Store;

// Engine modules the libfx roots use today; later slices replace them with the API names above.
pub const gateway_provider = @import("../core/gateway/gateway_provider.zig");
pub const provider_set = @import("../core/gateway/provider_set.zig");
pub const stream_provider = @import("../core/agent/stream_provider.zig");
pub const agent_steps = @import("../core/config/agent_steps.zig");
pub const context_contract = @import("../core/workspace/context_contract.zig");
pub const host = @import("../core/hosts/host.zig");
pub const secret = @import("../core/auth/secret.zig");
pub const host_attachments = @import("../core/hosts/host_attachments.zig");
pub const agent_checkpoint = @import("../core/agent/runtime/checkpoint.zig");
pub const io_mod = @import("../core/shared/io.zig");
pub const http_config = @import("mcp/mcp.zig").http_config;
pub const openai_codex = @import("../gateway/openai_codex.zig");
pub const google_gemini = @import("../gateway/google_gemini.zig");
pub const configured_provider = @import("../core/config/configured_provider.zig");
pub const provider_catalog = @import("../core/auth/provider_catalog.zig");
pub const model_provider = @import("../core/config/model_provider.zig");
pub const oauth_transport = @import("../core/auth/oauth_transport.zig");
pub const builtin_gateway = @import("../builtins/gateway.zig");
pub const builtin_modes = @import("../builtins/modes.zig");
pub const model_catalog = @import("../core/gateway/model_catalog.zig");
pub const output_contracts = @import("../core/output/output_contracts.zig");
pub const vercel_model_policy = @import("../gateway/vercel_model_policy.zig");
// The wasm root's panic handler: it installs this as its own `panic`.
pub const wasm_panic = @import("../core/hosts/wasm_panic.zig");
// The engine files and build options src/protocol/libfx/ reaches; later slices replace them with API names.
pub const build_options = @import("build_options");
pub const debug_trace = @import("../core/shared/debug_trace.zig");
pub const text_utils = @import("../core/shared/text_utils.zig");
pub const steering_limits = @import("../core/shared/steering_limits.zig");
pub const types = @import("../core/shared/types.zig");
pub const json_decode = @import("../core/shared/json_decode.zig");
pub const json_depth = @import("../core/shared/json_depth.zig");
pub const local_time = @import("../core/shared/local_time.zig");
pub const hold_marker = @import("../core/shared/hold_marker.zig");
pub const host_target = @import("../core/hosts/target.zig");
pub const runtime_profile = @import("../core/hosts/runtime_profile.zig");
pub const command_contract = @import("../core/execution/command_contract.zig");
pub const catalog_state = @import("mcp/mcp.zig").catalog_state;
pub const tool_dispatch = @import("../core/tooling/tooling.zig").tool_dispatch;
pub const tool_presentation = @import("../core/tooling/tooling.zig").tool_presentation;
pub const tool_result_errors = @import("../core/tooling/tooling.zig").tool_result_errors;
pub const toolbox = @import("../core/tooling/tooling.zig").toolbox;
pub const observation = @import("../core/agent/runtime/observation.zig");
pub const journal = @import("../core/agent/runtime/journal.zig");
pub const execution_memory = @import("../core/agent/execution_memory.zig");
pub const continuation = @import("continuation/continuation.zig");
pub const quiesce = @import("quiesce/quiesce.zig");
pub const session = @import("../core/session/session.zig");
pub const session_codec = @import("../core/session/session_codec.zig");
pub const session_adapter = @import("../core/session/session_adapter.zig");
pub const context_limits = @import("../core/config/context_limits.zig");
pub const model_tool_schema = @import("../core/tooling/tooling.zig").model_tool_schema;
pub const agent_runtime = @import("../core/agent/agent_runtime.zig");
pub const display_width = @import("../core/shared/display_width.zig");
pub const compaction_activity = @import("../core/output/compaction_activity.zig");
pub const command_output_content = @import("../core/tooling/tooling.zig").command_output_content;
pub const file_mutation_contract = @import("../host/tools/file_mutation_contract.zig");
pub const activity_status = @import("../core/output/activity_status.zig");
pub const diff = @import("../core/output/diff.zig");
pub const auth_runtime = @import("../core/auth/auth_runtime.zig");
pub const agent_frame = @import("../core/shared/agent_frame.zig");
pub const recovery_prompt = @import("../core/shared/recovery_prompt.zig");
pub const model_capabilities = @import("../core/config/model_capabilities.zig");
pub const mode_registry = @import("../core/modes/mode_registry.zig");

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
pub const subagent_agent_adapter = @import("../core/subagent/agent_adapter.zig");
pub const subagent_approval_registry = @import("../core/subagent/approval_registry.zig");
pub const subagent_authority = @import("../core/subagent/authority.zig");
pub const subagent_child_state = @import("../core/subagent/child_state.zig");
pub const subagent_delivery_test_controls = @import("../core/subagent/delivery_test_controls.zig");
pub const subagent_domain = @import("../core/subagent/domain.zig");
pub const subagent_execution = @import("../core/subagent/execution.zig");
pub const subagent_managed_owner = @import("../core/subagent/managed_owner.zig");
pub const subagent_model_contract = @import("../core/subagent/model_contract.zig");
pub const subagent_reports = @import("../core/subagent/reports.zig");
pub const subagent_tool_host = @import("../core/subagent/tool_host.zig");
pub const subagent_usage_ledger = @import("../core/subagent/usage_ledger.zig");
pub const captured_command = @import("../core/tooling/tooling.zig").captured_command;
pub const model_request_budget = @import("../core/tooling/tooling.zig").model_request_budget;
pub const shell_result_notice = @import("../core/tooling/tooling.zig").shell_result_notice;
pub const tool_args = @import("../core/tooling/tooling.zig").tool_args;
pub const tool_mcp_runtime = @import("../core/tooling/tooling.zig").tool_mcp_runtime;
pub const tool_projection = @import("../core/tooling/tooling.zig").tool_projection;
pub const tool_result_limits = @import("../core/tooling/tooling.zig").tool_result_limits;
pub const tool_runtime = @import("../host/tools/tool_runtime.zig");
pub const tool_set = @import("../core/tooling/tooling.zig").tool_set;
pub const tool_specs = @import("../core/tooling/tooling.zig").tool_specs;
pub const web_fetch_runtime = @import("../host/tools/web_fetch_runtime.zig");
pub const web_search_contract = @import("../host/tools/web_search_contract.zig");
pub const web_search_policy = @import("../host/tools/web_search_policy.zig");
pub const web_search_runtime = @import("../host/tools/web_search_runtime.zig");
pub const approval_decision = @import("permissions/permissions.zig").approval_decision;
pub const command_admission = @import("permissions/permissions.zig").command_admission;
pub const direct_command = @import("permissions/permissions.zig").direct_command;
pub const permission_gate = @import("permissions/permissions.zig").permission_gate;
pub const permission_request = @import("permissions/permissions.zig").permission_request;
pub const permissions = @import("permissions/permissions.zig");
pub const review_record = @import("permissions/permissions.zig").review_record;
pub const session_permission_state = @import("permissions/permissions.zig").session_permission_state;
pub const agent_execution_memory = @import("../core/agent/runtime/execution_memory.zig");
pub const agent_lifecycle = @import("../core/agent/runtime/lifecycle.zig");
pub const agent_tool_admission = @import("../core/agent/runtime/tool_admission.zig");
pub const agent_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
pub const assistant_stream = @import("../core/agent/runtime/assistant_stream.zig");
pub const reply_renderer = @import("../core/agent/runtime/reply_renderer.zig");
pub const cache_warmer = @import("../core/agent/runtime/cache_warmer.zig");
pub const effort_anchor = @import("../core/agent/runtime/effort_anchor.zig");
pub const prompt_context = @import("../core/agent/runtime/prompt_context.zig");
pub const question_answer = @import("../core/agent/question_answer.zig");
pub const request_recovery = @import("../core/agent/runtime/request_recovery.zig");
pub const runtime_context = @import("../core/agent/runtime/runtime_context.zig");
pub const tool_preparation = @import("../core/agent/tool_preparation.zig");
pub const user_hooks = @import("../core/agent/runtime/user_hooks.zig");
/// Test helpers for turns; only test code uses it.
pub const agent_test_support = @import("../core/agent/runtime/tests/support.zig");
pub const command_replay_store = @import("../core/session/command_replay_store.zig");
pub const js_host_session_store = @import("../core/session/js_host_session_store.zig");
pub const result_store = @import("../core/session/result_store.zig");
pub const session_catalog = @import("../core/session/session_catalog.zig");
pub const session_catalog_cache = @import("../core/session/session_catalog_cache.zig");
pub const session_child_store = @import("../core/session/session_child_store.zig");
pub const session_display_metadata = @import("../core/session/session_display_metadata.zig");
pub const session_json = @import("../core/session/session_json.zig");
pub const session_layout = @import("../core/session/session_layout.zig");
pub const session_log = @import("../core/session/session_log.zig");
pub const session_persistence = @import("../core/session/session_persistence.zig");
pub const session_store = @import("../core/session/session_store.zig");
pub const session_summary_codec = @import("../core/session/session_summary_codec.zig");
pub const session_title_generation = @import("../core/session/session_title_generation.zig");
pub const submission_state = @import("../core/session/submission_state.zig");
pub const v1_conversion = @import("../core/session/v1_conversion.zig");
pub const web_fetch_artifacts = @import("../core/session/web_fetch_artifacts.zig");

test "the front door names today's owners" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Turn);
}
