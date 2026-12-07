//! The socket a host fills for the engine: `lib.Socket`, today's
//! `AgentRuntimeDeps`. A host builds it once with `build`, from the parts
//! every host gives (`Core`), its configuration (`SocketConfig`), and the
//! options that differ between hosts (`HostOptions`). `expectSameSocket`
//! tests that two sockets are the same field for field.

const std = @import("std");
const deps = @import("agent/agent.zig").runtime_deps;

const Socket = deps.AgentRuntimeDeps;

fn Field(comptime name: []const u8) type {
    return @FieldType(Socket, name);
}

/// The type of an optional socket field once it is set.
fn Hook(comptime name: []const u8) type {
    return @typeInfo(Field(name)).optional.child;
}

/// What every host gives the engine, under the same contract.
pub const Core = struct {
    ctx: Field("ctx"),
    finalize_turn: Field("finalize_turn"),
    take_steering_boundary: Field("take_steering_boundary") = null,
    append_runtime_context: Field("append_runtime_context"),
    append_static_context: Field("append_static_context") = null,
    validate_tool_call: Field("validate_tool_call") = null,
    validate_tool_call_texts: Field("validate_tool_call_texts") = null,
    snapshot_mcp_definition: Field("snapshot_mcp_definition") = null,
    resolve_unselected_mcp_tool: Field("resolve_unselected_mcp_tool") = null,
    check_tool_availability: Field("check_tool_availability") = null,
    request_tool_permission: Field("request_tool_permission"),
    request_prepared_file_mutation_permission: Field("request_prepared_file_mutation_permission") = null,
    permission_target_for_call: Field("permission_target_for_call"),
    resolve_call_targets: Field("resolve_call_targets"),
    prepare_file_mutation: Field("prepare_file_mutation"),
    describe_target_failure: Field("describe_target_failure"),
    load_profile: Field("load_profile") = null,
    execute_tool_call: Field("execute_tool_call"),
    publish_committed_file_handoff: Field("publish_committed_file_handoff"),
    propagate_history_turn: Field("propagate_history_turn"),
    commit_context_compaction: Field("commit_context_compaction") = null,
    emit_event: Field("emit_event"),
    refresh_gateway_credential: Field("refresh_gateway_credential") = null,
    format_tool_execution_error: Field("format_tool_execution_error"),
    propagate_grant: Field("propagate_grant"),
    start_workspace_capture: Field("start_workspace_capture") = null,
    reach_workspace: Field("reach_workspace") = null,
    available_model_capabilities: Field("available_model_capabilities"),
    resolve_model_capabilities: Field("resolve_model_capabilities"),
    /// No default: every root names its snapshot host, and only one that
    /// never touches snapshots names the empty one.
    snapshots: Field("snapshots"),
};

/// What the host's configuration gives each socket.
pub const SocketConfig = struct {
    agent_stream_provider: Field("agent_stream_provider"),
    tool_registry: Field("tool_registry"),
    context_registry: Field("context_registry") = null,
    context_enabled: bool = false,
    observer: Field("observer") = null,
    cache_warmer: Field("cache_warmer") = null,
};

/// Where the host saves a turn as it goes.
pub const Store = union(enum) {
    /// Nothing is saved as the turn goes.
    none,
    /// fx's session log (v2), which also ends a turn that fails with no reply
    /// (`session_log_turns`).
    session_log: SessionLog,
    /// A host that saves only the turn's pieces itself, as fx-term.wasm's
    /// JavaScript host does.
    host_pieces: Hook("append_turn_piece"),
    /// A subagent's own log, which saves only each reply's usage: the
    /// child's turns reach its parent.
    child_log: Hook("record_usage"),
    /// The libfx journal, which keeps the turn's pieces in its host and
    /// ends a turn that fails with no reply itself (`turn_progress_cleared`).
    journal: Hook("append_turn_piece"),
};

pub const SessionLog = struct {
    append_turn_piece: Hook("append_turn_piece"),
    save_recovery_record: Hook("save_recovery_record"),
    record_usage: Hook("record_usage"),
    save_prompt_images: Hook("save_prompt_images"),
    /// The host ends a turn that fails with no reply itself, as `fx acp`
    /// does with `dropFailedV2Turn`, so the engine leaves that turn open.
    host_ends_failed_turns: bool = false,
};

/// What a host whose person answers asks them, and the composer it hands a
/// prompt back to.
pub const PersonHooks = struct {
    ask_out_of_credits: Field("ask_out_of_credits") = null,
    ask_daily_limit: Field("ask_daily_limit") = null,
    continue_selection: Field("continue_selection") = null,
    stored_sign_in_resumed: Field("stored_sign_in_resumed") = null,
    restore_failed_prompt: Field("restore_failed_prompt") = null,
    withdraw_accepted_input: Field("withdraw_accepted_input") = null,
    ask_resume_retry: Field("ask_resume_retry") = null,
};

pub const SteeringHooks = struct {
    wait_for_handoff_mail: Field("wait_for_handoff_mail") = null,
    turn_ends_by_explicit_cancel: Field("turn_ends_by_explicit_cancel") = null,
    stop_steering_detached_commands: Field("stop_steering_detached_commands") = null,
    cooperative_transport_pulse: Field("cooperative_transport_pulse") = null,
};

/// A child's authority and the activity its parent shows.
pub const ChildHooks = struct {
    live_tool_authority: Field("live_tool_authority") = null,
    tool_activity_recorder: Field("tool_activity_recorder") = null,
};

/// A host that holds a turn for its own restart, as the TUI does for an upgrade.
pub const RestartHooks = struct {
    mark_turn_yielded: Field("mark_turn_yielded") = null,
    hold_for_restart: Field("hold_for_restart") = null,
};

/// What the host reports about a turn's calls and requests.
pub const ReportHooks = struct {
    record_tool_call_rejected: Field("record_tool_call_rejected") = null,
    record_tool_call_failed: Field("record_tool_call_failed") = null,
    begin_route_recovery_request: Field("begin_route_recovery_request") = null,
};

/// The screen details a front end sets: how rows read, the compaction row,
/// and the live totals. They pass through the socket unchanged for now.
pub const Presentation = struct {
    render_assistant_text: bool = true,
    flush_assistant_stream_per_content_chunk: bool = false,
    resolve_tool_action_display_target: Field("resolve_tool_action_display_target") = null,
    resolve_command_placement: Field("resolve_command_placement") = null,
    describe_tool_action: Field("describe_tool_action"),
    describe_tool_action_completed: Field("describe_tool_action_completed"),
    describe_tool_action_denied: Field("describe_tool_action_denied"),
    dynamic_tool_available: Field("dynamic_tool_available") = null,
    subagent_status_renderer: Field("subagent_status_renderer") = null,
    compaction_activity: Field("compaction_activity") = null,
    compaction_failure: Field("compaction_failure") = null,
    report_usage: Field("report_usage") = null,
    report_inner_tool_usage: Field("report_inner_tool_usage") = null,
    diff_marker_styles: Field("diff_marker_styles") = .{},
};

/// What differs between hosts. Each hook is set only when the host's options
/// set it, as each host's socket did before the builder.
pub const HostOptions = struct {
    store: Store = .none,
    /// The turn's images are files the person named by path.
    images_by_path: bool = false,
    live_root_mode: Field("snapshot_root_permission_mode") = null,
    catalog_failure: Field("model_catalog_failure") = null,
    route_recovery_status: Field("save_route_recovery_status") = null,
    person: PersonHooks = .{},
    steering: SteeringHooks = .{},
    child: ChildHooks = .{},
    restart: RestartHooks = .{},
    host_tools: Field("publish_deferred_tool_completion") = null,
    /// Null keeps the socket's own `release_agent_terminal_lease`.
    terminals: ?Field("release_agent_terminal_lease") = null,
    reports: ReportHooks = .{},
    /// The libfx journal's progress record. It is apart from `store`
    /// because a session can hold a journal and a v2 log at once.
    recovery_checkpoint: Field("recovery_checkpoint") = null,
    presentation: Presentation,
};

/// The host's socket. It reads only its arguments.
pub fn build(core: Core, cfg: SocketConfig, opts: HostOptions) Socket {
    var socket: Socket = .{
        .ctx = core.ctx,
        .finalize_turn = core.finalize_turn,
        .take_steering_boundary = core.take_steering_boundary,
        .append_runtime_context = core.append_runtime_context,
        .append_static_context = core.append_static_context,
        .validate_tool_call = core.validate_tool_call,
        .validate_tool_call_texts = core.validate_tool_call_texts,
        .snapshot_mcp_definition = core.snapshot_mcp_definition,
        .resolve_unselected_mcp_tool = core.resolve_unselected_mcp_tool,
        .check_tool_availability = core.check_tool_availability,
        .request_tool_permission = core.request_tool_permission,
        .request_prepared_file_mutation_permission = core.request_prepared_file_mutation_permission,
        .permission_target_for_call = core.permission_target_for_call,
        .resolve_call_targets = core.resolve_call_targets,
        .prepare_file_mutation = core.prepare_file_mutation,
        .describe_target_failure = core.describe_target_failure,
        .load_profile = core.load_profile,
        .execute_tool_call = core.execute_tool_call,
        .publish_committed_file_handoff = core.publish_committed_file_handoff,
        .propagate_history_turn = core.propagate_history_turn,
        .commit_context_compaction = core.commit_context_compaction,
        .emit_event = core.emit_event,
        .refresh_gateway_credential = core.refresh_gateway_credential,
        .format_tool_execution_error = core.format_tool_execution_error,
        .propagate_grant = core.propagate_grant,
        .start_workspace_capture = core.start_workspace_capture,
        .reach_workspace = core.reach_workspace,
        .available_model_capabilities = core.available_model_capabilities,
        .resolve_model_capabilities = core.resolve_model_capabilities,
        .snapshots = core.snapshots,

        .agent_stream_provider = cfg.agent_stream_provider,
        .tool_registry = cfg.tool_registry,
        .context_registry = cfg.context_registry,
        .context_enabled = cfg.context_enabled,
        .observer = cfg.observer,
        .cache_warmer = cfg.cache_warmer,

        .image_folder_rules = opts.images_by_path,
        .snapshot_root_permission_mode = opts.live_root_mode,
        .model_catalog_failure = opts.catalog_failure,
        .save_route_recovery_status = opts.route_recovery_status,
        .ask_out_of_credits = opts.person.ask_out_of_credits,
        .ask_daily_limit = opts.person.ask_daily_limit,
        .continue_selection = opts.person.continue_selection,
        .stored_sign_in_resumed = opts.person.stored_sign_in_resumed,
        .restore_failed_prompt = opts.person.restore_failed_prompt,
        .withdraw_accepted_input = opts.person.withdraw_accepted_input,
        .ask_resume_retry = opts.person.ask_resume_retry,
        .wait_for_handoff_mail = opts.steering.wait_for_handoff_mail,
        .turn_ends_by_explicit_cancel = opts.steering.turn_ends_by_explicit_cancel,
        .stop_steering_detached_commands = opts.steering.stop_steering_detached_commands,
        .cooperative_transport_pulse = opts.steering.cooperative_transport_pulse,
        .live_tool_authority = opts.child.live_tool_authority,
        .tool_activity_recorder = opts.child.tool_activity_recorder,
        .mark_turn_yielded = opts.restart.mark_turn_yielded,
        .hold_for_restart = opts.restart.hold_for_restart,
        .publish_deferred_tool_completion = opts.host_tools,
        .record_tool_call_rejected = opts.reports.record_tool_call_rejected,
        .record_tool_call_failed = opts.reports.record_tool_call_failed,
        .begin_route_recovery_request = opts.reports.begin_route_recovery_request,
        .recovery_checkpoint = opts.recovery_checkpoint,

        .render_assistant_text = opts.presentation.render_assistant_text,
        .flush_assistant_stream_per_content_chunk = opts.presentation.flush_assistant_stream_per_content_chunk,
        .resolve_tool_action_display_target = opts.presentation.resolve_tool_action_display_target,
        .resolve_command_placement = opts.presentation.resolve_command_placement,
        .describe_tool_action = opts.presentation.describe_tool_action,
        .describe_tool_action_completed = opts.presentation.describe_tool_action_completed,
        .describe_tool_action_denied = opts.presentation.describe_tool_action_denied,
        .dynamic_tool_available = opts.presentation.dynamic_tool_available,
        .subagent_status_renderer = opts.presentation.subagent_status_renderer,
        .compaction_activity = opts.presentation.compaction_activity,
        .compaction_failure = opts.presentation.compaction_failure,
        .report_usage = opts.presentation.report_usage,
        .report_inner_tool_usage = opts.presentation.report_inner_tool_usage,
        .diff_marker_styles = opts.presentation.diff_marker_styles,
    };
    switch (opts.store) {
        .none => {},
        .session_log => |log| {
            socket.append_turn_piece = log.append_turn_piece;
            socket.save_recovery_record = log.save_recovery_record;
            socket.record_usage = log.record_usage;
            socket.save_prompt_images = log.save_prompt_images;
            socket.session_log_turns = !log.host_ends_failed_turns;
        },
        .host_pieces => |append| socket.append_turn_piece = append,
        .child_log => |record| socket.record_usage = record,
        .journal => |append| socket.append_turn_piece = append,
    }
    if (opts.terminals) |release| socket.release_agent_terminal_lease = release;
    return socket;
}

/// Fails with `error.SocketsDiffer` when `actual` differs from `expected` in
/// any field, and names the first one: the same function, the same context
/// pointer, the same slice, the same value. A field of a type it does not know
/// is a compile error, so a new socket field cannot pass unchecked.
pub fn expectSameSocket(expected: Socket, actual: Socket) error{SocketsDiffer}!void {
    try expectSame(Socket, "socket", expected, actual);
}

fn expectSame(comptime T: type, comptime path: []const u8, expected: T, actual: T) error{SocketsDiffer}!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .int, .@"enum" => if (expected != actual) return differ(path),
        .pointer => |pointer| switch (pointer.size) {
            .one, .many, .c => if (expected != actual) return differ(path),
            .slice => if (expected.ptr != actual.ptr or expected.len != actual.len) return differ(path),
        },
        .optional => |optional| {
            if (expected == null and actual == null) return;
            if (expected == null or actual == null) return differ(path);
            try expectSame(optional.child, path, expected.?, actual.?);
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Type| {
            try expectSame(Type, path ++ "." ++ name, @field(expected, name), @field(actual, name));
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("expectSameSocket cannot compare " ++ path ++ ", an untagged union " ++ @typeName(T));
            if (std.meta.activeTag(expected) != std.meta.activeTag(actual)) return differ(path);
            switch (expected) {
                inline else => |value, tag| try expectSame(@TypeOf(value), path ++ "." ++ @tagName(tag), value, @field(actual, @tagName(tag))),
            }
        },
        else => @compileError("expectSameSocket cannot compare " ++ path ++ ", a " ++ @typeName(T)),
    }
}

fn differ(comptime path: []const u8) error{SocketsDiffer} {
    std.debug.print("the sockets differ at {s}\n", .{path});
    return error.SocketsDiffer;
}
