//! The `shared` module: the small helpers that the engine, the host and the
//! screen all use. They hold no engine rule, do no work of their own, and
//! import nothing outside this folder, so each artifact can build them as one
//! named module (build.zig gives every artifact one instance of it). Code
//! outside this folder names a file here as `@import("shared").<name>`;
//! the files here import each other by path.

pub const agent_frame = @import("agent_frame.zig");
pub const ascii_case = @import("ascii_case.zig");
pub const awake_clock_testing = @import("awake_clock_testing.zig");
pub const bounded_process = @import("bounded_process.zig");
pub const cert_der_check = @import("cert_der_check.zig");
pub const child_wait = @import("child_wait.zig");
pub const collections = @import("collections.zig");
pub const darwin_process_spawn = @import("darwin_process_spawn.zig");
pub const debug_trace = @import("debug_trace.zig");
pub const diff = @import("diff.zig");
pub const display_width = @import("display_width.zig");
pub const durable_model = @import("durable_model.zig");
pub const entity_spans = @import("entity_spans.zig");
pub const file_picker_path = @import("file_picker_path.zig");
pub const fuzzy_match = @import("fuzzy_match.zig");
pub const gateway_error_format = @import("gateway_error_format.zig");
pub const history_range = @import("history_range.zig");
pub const hold_marker = @import("hold_marker.zig");
pub const http_pool = @import("http_pool.zig");
pub const input_loop_guard = @import("input_loop_guard.zig");
pub const io = @import("io.zig");
pub const ipv6_loopback = @import("ipv6_loopback.zig");
pub const json_comparison = @import("json_comparison.zig");
pub const json_decode = @import("json_decode.zig");
pub const json_depth = @import("json_depth.zig");
pub const language_script = @import("language_script.zig");
pub const leased_lock = @import("leased_lock.zig");
pub const lexical_relevance = @import("lexical_relevance.zig");
pub const list_window = @import("list_window.zig");
pub const local_address = @import("local_address.zig");
pub const local_time = @import("local_time.zig");
pub const mem_utils = @import("mem_utils.zig");
pub const message = @import("message.zig");
pub const mod_program = @import("mod_program.zig");
pub const model_context_encoding = @import("model_context_encoding.zig");
pub const net_connect = @import("net_connect.zig");
pub const net_proxy = @import("net_proxy.zig");
pub const open_job = @import("open_job.zig");
pub const os_errors = @import("os_errors.zig");
pub const poll_once = @import("poll_once.zig");
pub const process_group = @import("process_group.zig");
pub const profile_paths = @import("profile_paths.zig");
pub const provider_id = @import("provider_id.zig");
pub const quiet_notice = @import("quiet_notice.zig");
pub const recovery_prompt = @import("recovery_prompt.zig");
pub const repo_path = @import("repo_path.zig");
pub const select_watch = @import("select_watch.zig");
pub const self_exe = @import("self_exe.zig");
pub const sort_utils = @import("sort_utils.zig");
pub const steering_limits = @import("steering_limits.zig");
pub const target = @import("target.zig");
pub const terminal_env = @import("terminal_env.zig");
pub const terminal_hangup = @import("terminal_hangup.zig");
pub const test_markers = @import("test_markers.zig");
pub const test_pty = @import("test_pty.zig");
pub const testing_allocator = @import("testing_allocator.zig");
pub const testing_event = @import("testing_event.zig");
pub const testing_fifo = @import("testing_fifo.zig");
pub const testing_listener = @import("testing_listener.zig");
pub const testing_signal_storm = @import("testing_signal_storm.zig");
pub const testing_threads = @import("testing_threads.zig");
pub const text_utils = @import("text_utils.zig");
pub const theme = @import("theme.zig");
pub const theme_retint = @import("theme_retint.zig");
pub const tls_roots = @import("tls_roots.zig");
pub const token_estimate = @import("token_estimate.zig");
pub const token_pass = @import("token_pass.zig");
pub const tool_result_cut_marker = @import("tool_result_cut_marker.zig");
pub const types = @import("types.zig");
pub const unicode_classes = @import("unicode_classes.zig");
pub const unicode_display_data = @import("unicode_display_data.zig");
pub const url_authority = @import("url_authority.zig");
pub const wildcard = @import("wildcard.zig");
pub const workspace_path = @import("workspace_path.zig");

// Compiles every file's tests in the module's own test builds
// (`zig build test-shared`).
test {
    @import("std").testing.refAllDecls(@This());
}
