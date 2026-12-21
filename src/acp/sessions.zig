const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const mods_included = @import("../core/config/experiment_build.zig").native;
const io_mod = @import("../core/shared/io.zig");
const local_time = @import("../core/shared/local_time.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const agent_frame = @import("../core/shared/agent_frame.zig");
const recovery_prompt = @import("../core/shared/recovery_prompt.zig");
const turn_continuation = @import("../core/continuation/continuation.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const jsonrpc = @import("jsonrpc.zig");
const output_contracts = if (host_target.is_wasm)
    struct {}
else
    @import("../core/output/output_contracts.zig");
const libfx_hooks = @import("libfx_hooks.zig");
const acp_types = @import("types.zig");
const mcp_servers = @import("mcp_servers.zig");
const client_instructions = @import("client_instructions.zig");
const tool_call_identities = @import("../core/mcp/tool_call_identities.zig");
const workspace_binding = @import("workspace_binding.zig");
const server = @import("server.zig");
const prompt_handler = @import("prompt.zig");
const catalog_update = @import("catalog_update.zig");
const session_codec = @import("../core/session/session_codec.zig");
const session_display_metadata = @import("../core/session/session_display_metadata.zig");
const session_store = @import("../core/session/session_store.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const resume_folder = @import("../core/session/resume_folder.zig");
const session_sink = @import("../core/session/session_sink.zig");
const session_store_paths = @import("../core/session/session_store_paths.zig");
const session_runtime = @import("../core/session/session.zig");
const agent_execution_memory = @import("../core/agent/execution_memory.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const toolbox = @import("../core/tooling/toolbox.zig");
const mcp_tool_words = @import("../core/mcp/tool_words.zig");
const runtime_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
const read_result_presentation = @import("../core/tooling/read_tool_result_presentation.zig");
const history_pages = @import("history_pages.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const project_config = @import("../core/mcp/project_config.zig");
const builtin_mcp = @import("../builtins/mcp.zig");
const workspace_config = @import("../core/mcp/workspace_config.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const host = @import("../core/hosts/host.zig");
const host_target = @import("../core/hosts/target.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const credentials = @import("../core/auth/credentials.zig");
const model_provider = @import("../core/config/model_provider.zig");
const provider_catalog = @import("../core/auth/provider_catalog.zig");
const provider_picker_catalog = @import("../core/auth/provider_picker_catalog.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const types = @import("../core/shared/types.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const fake_server = @import("../core/mcp_host/fake_server.zig");
const mcp_runtime = @import("../core/mcp_host/runtime.zig");
const builtin_tools = @import("../builtins/tools.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const test_builtin_gateway = if (builtin.is_test)
    @import("../builtins/gateway.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;

/// The session id a `libfx/new` request names, or null when it names none.
/// The id reaches gateway headers, so it must pass the session layout rules.
/// Caller owns the returned slice.
fn requestedLibfxSessionId(alloc: Allocator, params_raw: ?[]const u8) error{ InvalidSessionId, OutOfMemory }!?[]u8 {
    const raw = params_raw orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionId,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSessionId;
    const value = parsed.value.object.get("sessionId") orelse return null;
    switch (value) {
        .null => return null,
        .string => |id| {
            session_store_paths.validateSessionId(id) catch return error.InvalidSessionId;
            return try alloc.dupe(u8, id);
        },
        else => return error.InvalidSessionId,
    }
}

test "hook configuration OOM is not converted to an ACP parameter error" {
    const Fixture = struct {
        fail_index: usize = 0,
        alloc_index: usize = 0,
        writes: usize = 0,
        fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const index = self.alloc_index;
            self.alloc_index += 1;
            if (index == self.fail_index) return null;
            return std.testing.allocator.rawAlloc(len, alignment, ret);
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
            std.testing.allocator.rawFree(memory, alignment, ret);
        }
        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }
    };
    const Handler = *const fn (*server.ServerState, Allocator, *jsonrpc.Message) anyerror!void;
    const handlers = if (comptime host_target.is_wasm) [_]Handler{ handleNewLibfxSession, handleNewWasmSession, handleLoadWasmSession } else [_]Handler{ handleNewLibfxSession, handleNewSession, handleLoadSession, handleResumeSession };
    for (handlers) |handler| {
        var fixture: Fixture = .{};
        const alloc: Allocator = .{ .ptr = &fixture, .vtable = &.{ .alloc = Fixture.allocate, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = Fixture.free } };
        if (handler == handleNewLibfxSession) {
            // That handler parses the optional session ID first, even for {}.
            // Fail the first hooks allocation, not an allocation in that parse.
            fixture.fail_index = std.math.maxInt(usize);
            try std.testing.expect(try requestedLibfxSessionId(alloc, "{}") == null);
            fixture.fail_index = fixture.alloc_index;
            fixture.alloc_index = 0;
        }
        var state: server.ServerState = undefined;
        state.writer = jsonrpc.Writer.initCallback(&fixture, Fixture.write);
        var message: jsonrpc.Message = .{ .params_raw = "{}" };
        try std.testing.expectError(error.OutOfMemory, handler(&state, alloc, &message));
        try std.testing.expectEqual(@as(usize, 0), fixture.writes);
    }
}

pub fn handleNewLibfxSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !void {
    // Checked before the active session is released, so a bad request
    // leaves it in place.
    const requested = requestedLibfxSessionId(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSessionId => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid sessionId",
        }),
    };
    var requested_owned = requested != null;
    defer if (requested_owned) alloc.free(requested.?);
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    server.stopSubagentsForSwitch(state);
    try server.releaseActiveSession(state);
    requested_owned = false;
    const session_id = requested orelse try session_store.generateSessionId(alloc);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model = try alloc.dupe(u8, state.selected_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);

    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .observer_hooks = observer_hooks,
        .session_id = session_id,
        .model = model,
        .provider = state.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .turn_settings = state.turn_settings,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session_id, observer_hooks);
}

pub fn handleNewWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    try server.releaseActiveSession(state);

    var durable = try freshAcpState(state, alloc, state.workspace_root);
    var durable_owned = true;
    defer if (durable_owned) durable.deinit(alloc);
    const session_id = try alloc.dupe(u8, durable.id);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    // The session runs with the run's pair, which may be the environment's;
    // its first snapshot keeps the settings' pair (`freshAcpState`).
    const model = try alloc.dupe(u8, state.configured_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    const provider = state.provider;
    const sink = session_sink.SessionSink.createSnapshot(alloc, state.cfg.snapshot_door, durable) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to create session",
        });
    durable_owned = false;

    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .session_id = session_id,
        .sink = sink,
        .run_sources = startingRunSources(state),
        .model = model,
        .provider = provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .turn_settings = state.turn_settings,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;

    try writeNewSessionResponse(state, alloc, msg, session_id, observer_hooks);
}

/// What a save of the whole session takes from `session` beside its history:
/// its model and speeds, each with where it came from, so the save keeps
/// only the session's own choices.
pub fn liveSession(session: *const server.ActiveSessionState) session_sink.LiveSession {
    return .{
        .provider = .{ .value = session.provider, .source = session.run_sources.provider },
        .model = .{ .value = session.model, .source = session.run_sources.model },
        .effort = .{ .value = session.turn_settings.effort, .source = session.run_sources.effort },
        .fast_mode = .{ .value = session.turn_settings.fast_mode, .source = session.run_sources.fast_mode },
        .ultrafast_mode = .{ .value = session.turn_settings.ultrafast_mode, .source = session.run_sources.ultrafast_mode },
        .now_ms = io_mod.milliTimestamp(),
    };
}

/// Where a wasm session's provider, model, and speeds come from as it
/// starts: the environment's, where the process has one, else what the
/// session keeps.
fn startingRunSources(state: *const server.ServerState) server.RunSources {
    return .{
        .provider = if (state.process_provider_override) .env else .session,
        .model = if (state.process_model_override) .env else .session,
        .effort = if (state.process_effort_override != null) .env else .session,
        .fast_mode = if (state.process_fast_override != null) .env else .session,
        .ultrafast_mode = if (state.process_ultrafast_override != null) .env else .session,
    };
}

/// Where a native session's provider and model come from: `fx acp`'s
/// `--provider` and `--model`, the environment's `FX_PROVIDER` and
/// `FX_MODEL`, else the session's own. A new session keeps the flags' pair
/// and never the environment's, and a model the client picks is kept only
/// with a provider that is not the environment's (`session_codec.runChoices`).
fn nativeRunSources(state: *const server.ServerState) server.RunSources {
    return .{
        .provider = if (state.cfg.provider_override != null) .flag else if (state.process_provider_override) .env else .session,
        .model = if (state.cfg.model_override != null) .flag else if (state.process_model_override) .env else .session,
    };
}

/// Saves the whole session to a wasm host's snapshot store
/// (`SessionSink.wholeSessionChanged`). The caller holds the session's write
/// lock.
pub fn commitWasmSessionLocked(session: *server.ActiveSessionState) !void {
    try session.sink.wholeSessionChanged(&session.session_rt, liveSession(session));
}

test "ACP ultrafast WASM saves preserve baselines and failed preference writes roll back" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const commitWasmSession = struct {
        fn commit(session: *server.ActiveSessionState) !void {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            try commitWasmSessionLocked(session);
        }
    }.commit;
    const Host = struct {
        var status: i32 = 0;
        var stored_ultrafast: bool = false;
        var expected_revision_matched: bool = false;

        fn commit(alloc: Allocator, saved: session_codec.DurableSessionState, expected: ?[]const u8) anyerror![]u8 {
            expected_revision_matched = std.mem.eql(u8, expected orelse "", "next");
            if (status == -2) return error.SessionRevisionConflict;
            if (status != 0) return error.SessionStoreUnavailable;
            stored_ultrafast = saved.preferences.ultrafast_mode;
            return alloc.dupe(u8, "next");
        }
    };
    Host.status = 0;
    Host.stored_ultrafast = false;
    Host.expected_revision_matched = false;
    const alloc = std.testing.allocator;
    var state = server.ServerState{
        .alloc = alloc,
        .cfg = acpSessionTestConfig(),
        .writer = jsonrpc.Writer.init(),
        .configured_model = @constCast("openai/test"),
        .seed_model = @constCast("openai/test"),
        .configured_ultrafast_mode = true,
    };
    var fresh = try freshAcpState(&state, alloc, "/workspace");
    const sink = session_sink.SessionSink.snapshotForTest(alloc, session_sink.snapshotDoorForTest(Host.commit), fresh) catch |err| {
        fresh.deinit(alloc);
        return err;
    };
    var active = server.ActiveSessionState{
        .session_id = @constCast("wasm-test"),
        .sink = sink,
        .model = @constCast("openai/test"),
        .mode = "default",
        .workspace_root = "/workspace",
        .api_key = "",
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(4),
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
    defer active.session_rt.deinit(alloc);
    defer active.sink.close();
    try commitWasmSession(&active);
    try std.testing.expect(Host.stored_ultrafast);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.ultrafast_mode);
    try std.testing.expect(!active.turn_settings.ultrafast_mode);
    try server.commitActiveSessionUltrafast(std.testing.allocator, &active, false);
    try std.testing.expect(!Host.stored_ultrafast);
    try std.testing.expect(!active.sink.savedSnapshot().?.preferences.ultrafast_mode);
    for ([_]i32{ -2, -1 }) |status| {
        Host.status = status;
        try std.testing.expectError(
            if (status == -2) error.SessionRevisionConflict else error.SessionStoreUnavailable,
            server.commitActiveSessionUltrafast(std.testing.allocator, &active, true),
        );
        try std.testing.expect(!active.turn_settings.ultrafast_mode);
        try std.testing.expect(!active.sink.savedSnapshot().?.preferences.ultrafast_mode);
        try std.testing.expect(!Host.stored_ultrafast);
        try std.testing.expect(Host.expected_revision_matched);
    }
    Host.status = 0;
    try server.commitActiveSessionUltrafast(std.testing.allocator, &active, true);
    // A refused save keeps the revision of the last save that landed.
    try std.testing.expect(Host.expected_revision_matched);
    try std.testing.expect(active.turn_settings.ultrafast_mode);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.ultrafast_mode);
    Host.status = -2;
    try std.testing.expectError(error.SessionRevisionConflict, server.commitActiveSessionUltrafast(std.testing.allocator, &active, false));
    try std.testing.expect(active.turn_settings.ultrafast_mode);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.ultrafast_mode);
    try std.testing.expect(Host.stored_ultrafast);
    Host.status = 0;
    // The environment's Ultrafast applies to the run, and no save keeps it,
    // a compaction's neither.
    active.turn_settings.ultrafast_mode = false;
    active.run_sources.ultrafast_mode = .env;
    try commitWasmSession(&active);
    try std.testing.expect(Host.stored_ultrafast);
    try active.sink.wholeSessionCompacted(&active.session_rt, &.{}, liveSession(&active));
    try std.testing.expect(Host.stored_ultrafast);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.ultrafast_mode);
    // The same for effort and Fast; a value the client chose is kept.
    active.turn_settings.effort = .literal("high");
    active.run_sources.effort = .env;
    active.turn_settings.fast_mode = true;
    active.run_sources.fast_mode = .env;
    try commitWasmSession(&active);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.effort.eql(.auto));
    try std.testing.expect(!active.sink.savedSnapshot().?.preferences.fast_mode);
    active.run_sources.effort = .flag;
    try commitWasmSession(&active);
    try std.testing.expect(active.sink.savedSnapshot().?.preferences.effort.eql(.literal("high")));
}

pub fn handleNewSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    // Validate the client system prompt before any session side effect.
    var client_system_prompt = client_instructions.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = client_instructions.parseErrorMessage(err),
        }),
    };
    defer if (client_system_prompt) |text| alloc.free(text);
    var workspace = workspace_binding.prepare(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (workspace) |*binding| binding.deinit(alloc);
    const workspace_root = if (workspace) |binding| binding.root else state.workspace_root;
    var mcp_configs = mcp_servers.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (try mcp_servers.duplicateNameMessage(alloc, &mcp_configs)) |message| {
        defer alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = message });
    }
    if (!state.cfg.allowsAcpMcp() and mcp_configs.items.items.len > 0) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "MCP servers are unavailable in this runtime",
        });
    }
    if (state.cfg.allowsAcpMcp()) {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(state),
        );
    }
    defer if (state.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.internal_error,
        .message = "Session store not available",
    });
    session_host_owned = false;
    return startV2Session(state, alloc, msg, v2_store, .{
        .observer_hooks = observer_hooks,
        .mcp_host = session_host,
        .workspace = if (workspace) |*binding| binding else null,
        .client_system_prompt = &client_system_prompt,
    });
}

/// What `session/new` hands `startV2Session`.
const V2Start = struct {
    observer_hooks: ?libfx_hooks.Config = null,
    /// Owned; the session takes it over.
    mcp_host: ?*mcp_host.Host = null,
    /// The request's `cwd`, borrowed as in v1.
    workspace: ?*workspace_binding.Binding,
    /// Owned by the caller. The session takes the text over on success, and
    /// this is then set to null.
    client_system_prompt: *?[]u8,
};

/// `session/new` on v2. The session stays in memory until its first prompt,
/// so one that never gets a prompt leaves no session behind (D24). A client
/// prompt goes to the side folder at once, as v1 saves it (D27).
fn startV2Session(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    v2_store: *session_adapter.Store,
    start: V2Start,
) !void {
    const session_host = start.mcp_host;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const workspace_root = if (start.workspace) |binding| binding.root else state.workspace_root;
    // Every check that can refuse the new session runs before the active
    // prompt stops, so a refused request leaves it running (R2.4, R3.8).
    var plan = (try planOrRefuse(state, alloc, msg, workspace_root, null)) orelse return;
    defer plan.deinit(alloc);
    // A session whose first prompt could not send anything is refused here
    // too, and the client hears which sign-in to run. A launch read still
    // running is this session's sign-in, as with `session/load`.
    var staged_credential: ?credentials.Credential = if (server.startupCredentialCovers(state, plan.provider))
        null
    else
        server.prepareCredentialForProvider(state, plan.provider) catch |err|
            return state.writer.writeError(alloc, msg.id, server.signInRequiredError(alloc, err, plan.provider) orelse return err);
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    try server.settleStartupCredentialForSessionStart(state, plan.waitsForTeam());
    // The new session replaces the active one, so its prompt ends first and
    // the wait below holds no prompt's `session/cancel` or EOF.
    server.cancelAndReapActivePrompt(state);
    // A first sign-in starts the team's checks before the start model waits
    // on them, as the launch credential does.
    if (staged_credential) |*credential| if (server.adoptFirstSignIn(state, plan.provider, credential)) {
        credential.deinit(alloc);
        staged_credential = null;
    };
    // The wait asks for the server provider's catalog, so it carries the
    // credential this session takes for that provider, not the one that
    // another provider's saved chat or a switch left the server.
    const session_credential: ?*const credentials.Credential = if (staged_credential) |*credential|
        if (plan.provider.same_authority(state.provider)) credential else null
    else
        null;
    try server.awaitTokenPassForSessionStart(state, plan.waitsForTeam(), session_credential);
    var pair = try server.finishSessionPair(state, alloc, &plan);
    defer pair.deinit(alloc);
    // The session runs with the run's pair, which may be the environment's;
    // its log keeps the settings' pair, or the start model it runs
    // (`session_pair.savedModel`), with `fx acp`'s flags over it
    // (`nativeRunSources`).
    const run_sources = nativeRunSources(state);
    const seed_preferences = (session_codec.DurableSessionPreferences{
        .provider = state.seed_provider,
        .model = pair.seed_model.?,
        .effort = state.turn_settings.effort,
        .fast_mode = pair.saved_fast_mode,
        .ultrafast_mode = state.configured_ultrafast_mode,
    }).withRunChoices(session_codec.runChoices(.{
        .provider = .{ .value = pair.provider, .source = run_sources.provider },
        .model = .{ .value = pair.model, .source = run_sources.model },
        .durable_provider_model = pair.flag_provider_model,
    }));
    const sink = session_sink.SessionSink.createLog(alloc, v2_store, workspace_root, .acp, .{
        .preferences = seed_preferences,
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    }) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to create session" });
    var sink_owned = true;
    defer if (sink_owned) sink.close();
    if (start.client_system_prompt.*) |text| {
        sink.clientSystemPrompt(text) catch |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
        };
    }
    const session_id = try alloc.dupe(u8, sink.id().?);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model_copy = try alloc.dupe(u8, pair.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    session_rt.configureWebFetchArtifactBlobs(alloc, try sink.childCapability(), sink.id().?);
    activateSession(state, .{
        .session_id = session_id,
        .sink = sink,
        .run_sources = run_sources,
        .model = model_copy,
        .provider = pair.provider,
        .credential = if (staged_credential) |*credential| credential else null,
        .fast_mode = pair.speeds.fast_mode,
        .ultrafast_mode = pair.speeds.ultrafast_mode,
        .effort = state.turn_settings.effort,
        .session_rt = session_rt,
        .mcp_host = session_host,
        .client_system_prompt = start.client_system_prompt.*,
        .workspace = start.workspace,
    }) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    start.client_system_prompt.* = null;
    sink_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session_id, start.observer_hooks);
}

/// `server.planSessionPair`, or null once it answered `msg` with the
/// not-selected refusal, which starts or loads nothing. Caller deinits it.
fn planOrRefuse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    workspace_root: []const u8,
    saved: ?session_codec.ProviderModel,
) !?server.PairPlan {
    return server.planSessionPair(state, alloc, workspace_root, saved) catch |err| {
        const message = config_runtime.modelNotSelectedMessage(err) orelse return err;
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_request, .message = message });
        return null;
    };
}

/// Both steps of a loaded session's pair, which never waits for the team:
/// a load keeps its saved model or reads its settings, and never takes the
/// start model. Null once it answered `msg` with the refusal.
fn loadedPairOrRefuse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    workspace_root: []const u8,
    saved: session_codec.ProviderModel,
) !?server.SessionPair {
    var plan = (try planOrRefuse(state, alloc, msg, workspace_root, saved)) orelse return null;
    defer plan.deinit(alloc);
    return try server.finishSessionPair(state, alloc, &plan);
}

fn writeNewSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    setObserverHooks(state, observer_hooks);
    try takeCatalogForSetupReply(state);
    var options: std.Io.Writer.Allocating = .init(alloc);
    defer options.deinit();
    try writeConfigOptions(&options.writer, state, activeConfigChoice(state));
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"configOptions\":");
    try out.writer.writeAll(options.writer.buffered());
    try out.writer.writeAll(",\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.active_session.?.mode, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.cfg.mode_registry);
    try out.writer.writeByte('}');
    if (state.active_session.?.observer_hooks != null) try out.writer.writeAll(",\"_meta\":{\"fx\":{\"hooksVersion\":1}}");
    try out.writer.writeByte('}');

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());

    try sendAvailableCommandsForState(state, alloc, session_id);
    prompt_handler.sendStartupNotes(state, session_id);
    if (state.client_config_option_updates) catalog_update.afterSetupReply(state, alloc, options.writer.buffered());
}

/// Before a `session/load` or `session/resume` changes anything, for a
/// client that reads the models only from the setup reply: that reply waits
/// for the catalog, which loads with the launch credential, so the open waits
/// for the credential first. Then a read that fails, EOF, or a cancel of the
/// request ends it before the active session changes and before any history
/// goes out, and a cancel leaves the read for the next use. A client that
/// applies `config_option_update` opens at once, and the models follow.
fn settleBeforeSetupReply(state: *server.ServerState, provider: model_provider.ProviderId) !void {
    if (state.client_config_option_updates) return;
    if (!server.startupCredentialCovers(state, provider)) return;
    try server.settleStartupCredential(state);
}

/// Before a setup reply. A client that applies `config_option_update` gets
/// what fx holds at once, and `catalog_update` sends what the load changes.
/// Another client reads the models only from the reply, so the reply waits
/// for the catalog, as before.
fn takeCatalogForSetupReply(state: *server.ServerState) !void {
    if (state.client_config_option_updates) return catalog_update.takeLanded(state);
    try server.refreshModelCatalogForOptions(state);
}

pub fn handleLoadWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const session_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string) value.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
        else
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
    else
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });

    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) {
            var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
            defer sources.deinit(alloc);
            var scratch = std.heap.ArenaAllocator.init(state.alloc);
            defer scratch.deinit();
            for (active.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(.{ .state = state, .scratch = &scratch }, alloc, session_id, &sources, turn);
            try sendActiveSessionInfoUpdate(state, alloc);
            setObserverHooks(state, observer_hooks);
            return writeLoadSessionResponse(state, alloc, msg, active.model, observer_hooks, null);
        }
    }

    const sink = (session_sink.SessionSink.loadSnapshot(alloc, state.cfg.snapshot_door, session_id) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Session could not be loaded" })) orelse
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Session not found" });
    var sink_owned = true;
    defer if (sink_owned) sink.close();
    const saved = sink.savedSnapshot().?;
    const sid_copy = try alloc.dupe(u8, saved.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    if (saved.preferences.provider != .gateway) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Subscription models are unavailable in this WASM runtime",
        });
    }
    var run_pair = (try loadedPairOrRefuse(state, alloc, msg, state.workspace_root, .{ .provider = saved.preferences.provider, .model = saved.preferences.model })) orelse return;
    defer run_pair.deinit(alloc);
    const model_copy = try alloc.dupe(u8, run_pair.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        saved.conversation_language,
        saved.history,
        saved.permission_state,
    );

    try server.releaseActiveSession(state);
    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .session_id = sid_copy,
        .sink = sink,
        .run_sources = startingRunSources(state),
        .model = model_copy,
        .provider = run_pair.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .turn_settings = sessionTurnSettings(state, restoredRunSettings(state, saved.preferences)),
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    sink_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    var scratch = std.heap.ArenaAllocator.init(state.alloc);
    defer scratch.deinit();
    for (state.active_session.?.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(.{ .state = state, .scratch = &scratch }, alloc, session_id, &sources, turn);
    try sendActiveSessionInfoUpdate(state, alloc);
    setObserverHooks(state, observer_hooks);
    try writeLoadSessionResponse(state, alloc, msg, state.active_session.?.model, observer_hooks, null);
}

pub fn handleListWasmSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const entries = session_sink.SessionSink.listSnapshots(alloc, state.cfg.snapshot_door) catch
        return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    defer {
        for (entries) |*entry| entry.deinit(alloc);
        alloc.free(entries);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessions\":[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(entry.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(state.workspace_root, &out.writer);
        if (try formatIso8601(alloc, entry.updated_at_ms)) |iso| {
            defer alloc.free(iso);
            try out.writer.writeAll(",\"updatedAt\":");
            try writeJsonStr(iso, &out.writer);
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

pub fn handleRemoveWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing params" });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const value = if (parsed.value == .object) parsed.value.object.get("sessionId") else null;
    const session_id = if (value) |id| if (id == .string) id.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" }) else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    session_sink.SessionSink.removeSnapshot(state.cfg.snapshot_door, session_id) catch return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to remove session" });
    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) try server.releaseActiveSession(state);
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

const RestoreKind = enum {
    load,
    reconnect,

    fn replaysHistory(self: RestoreKind) bool {
        return self == .load;
    }
};

pub fn handleLoadSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .load);
}

pub fn handleResumeSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .reconnect);
}

fn handleRestoreSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    const session_id = blk: {
        if (parsed.value == .object) {
            if (parsed.value.object.get("sessionId")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    };

    // A saved session whose client folder is gone opens in the folder `fx
    // acp` started in, not one another session bound, and the client is
    // told; `session/new` still refuses (D112).
    var gone_cwd: ?[]const u8 = null;
    var workspace = workspace_binding.prepare(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CwdMissing => missing: {
            gone_cwd = requestCwd(parsed.value) orelse return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = workspace_binding.prepareErrorMessage(err),
            });
            debug_trace.logf("acp", "event=restore_cwd_missing bytes={d}", .{gone_cwd.?.len});
            break :missing workspace_binding.prepareLaunchFolder(state, alloc) catch |launch_err| switch (launch_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_params,
                    .message = workspace_binding.prepareErrorMessage(launch_err),
                }),
            };
        },
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (workspace) |*binding| binding.deinit(alloc);
    const workspace_root = if (workspace) |binding| binding.root else state.workspace_root;

    var mcp_configs = switch (kind) {
        .load => mcp_servers.parse(alloc, msg.params_raw),
        .reconnect => mcp_servers.parseResume(alloc, msg.params_raw),
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (try mcp_servers.duplicateNameMessage(alloc, &mcp_configs)) |message| {
        defer alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = message });
    }
    if (!state.cfg.allowsAcpMcp()) {
        if (mcp_configs.items.items.len > 0) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "MCP servers are unavailable in this runtime",
            });
        }
    } else {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(state),
        );
    }
    defer if (state.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();

    if (state.active_session) |*active| {
        // Loading the active session into another workspace releases it and
        // reopens it through the ordinary rebinding path below.
        if (sameSessionId(active.session_id, session_id) and workspace != null) {
            // Its pair in the new workspace is checked while it still runs,
            // so a refusal leaves its prompt running (R2.4, R3.8).
            var saved = try active.sink.currentPreferences(alloc);
            defer saved.deinit(alloc);
            var checked = (try planOrRefuse(state, alloc, msg, workspace_root, .{ .provider = saved.provider, .model = saved.model })) orelse return;
            const checked_provider = checked.provider;
            checked.deinit(alloc);
            try settleBeforeSetupReply(state, checked_provider);
            server.cancelAndReapActivePrompt(state);
            server.stopSubagentsForReopen(state);
            try server.releaseActiveSession(state);
        }
    }
    // Only a load replays history, so only a load sends it in pages.
    const paged = kind.replaysHistory() and parsed.value == .object and (acp_types.fxMetaBool(parsed.value.object, "historyPages") orelse false);
    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) {
            try settleBeforeSetupReply(state, active.provider);
            return reloadActiveSession(state, alloc, msg, kind, paged, &mcp_configs, session_host, &session_host_owned, observer_hooks, gone_cwd);
        }
    }

    var sink: session_sink.SessionSink = .none;
    var sink_owned = true;
    defer if (sink_owned) sink.close();
    var v2_resumed: ?session_adapter.Resumed = null;
    defer if (v2_resumed) |*value| value.deinit(alloc);
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.internal_error,
        .message = "Session store not available",
    });
    {
        // Converting a v1 session can be slow; the client is told why (D61).
        var notice: ConversionNotice = .{ .state = state, .session_id = session_id, .replays_history = kind.replaysHistory() };
        v2_store.notice = .{ .context = &notice, .emit = ConversionNotice.emit };
        defer v2_store.notice = null;
        // The log opens before the sink takes it: a sink written in place
        // would hold the log's case before the open, and a failed open would
        // then close a log that never opened.
        // One try of the writer lock, so a session open in another fx is
        // busy at once; `resumeSessionWithoutWaiting` says why that is safe.
        sink = session_sink.SessionSink.openLog(alloc, v2_store, session_id, workspace_root, .acp) catch |err| {
            // A session that is not saved is refused for its cwd, as before.
            if (gone_cwd != null and namesNoSavedSession(err)) return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = workspace_binding.prepareErrorMessage(error.CwdMissing),
            });
            return handleLoadFailure(state, alloc, msg, session_id, err);
        };
        v2_resumed = sink.durableState(alloc, workspace_root) catch |err|
            return handleLoadFailure(state, alloc, msg, session_id, err);
    }
    const durable: *const session_codec.DurableSessionState = &v2_resumed.?.state;

    const sid_copy = try alloc.dupe(u8, durable.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    // The refusal comes before the session loads.
    var run_pair = (try loadedPairOrRefuse(state, alloc, msg, workspace_root, .{ .provider = durable.preferences.provider, .model = durable.preferences.model })) orelse return;
    defer run_pair.deinit(alloc);
    const effective_provider = run_pair.provider;
    const effective_model = run_pair.model;
    try settleBeforeSetupReply(state, effective_provider);
    // The launch credential read, while it runs, is this session's sign-in:
    // the session opens now, and its first prompt waits for the read.
    var staged_credential = if (server.startupCredentialCovers(state, effective_provider)) null else server.prepareCredentialForProvider(state, effective_provider) catch |err|
        return state.writer.writeError(alloc, msg.id, server.signInRequiredError(alloc, err, effective_provider) orelse return err);
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    const model_copy = try alloc.dupe(u8, effective_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);

    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        durable.conversation_language,
        durable.history,
        durable.permission_state,
    );
    // Read before the active session is released, so an unreadable prompt
    // fails this restore without replacing a different active session. A
    // same-session `cwd` rebind has already released it above.
    var client_system_prompt: ?[]u8 = restoredClientSystemPrompt(state.alloc, sink) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ClientSystemPromptUnreadable => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session client system prompt could not be restored",
        }),
    };
    defer if (client_system_prompt) |text| state.alloc.free(text);
    // The session's downloads are its blobs (D44).
    session_rt.configureWebFetchArtifactBlobs(alloc, try sink.childCapability(), sink.id().?);
    // A load keeps its saved fast mode over `--fast`, and never runs fast and
    // ultrafast together (`restoredSpeeds`).
    const speeds = durable.preferences.restoredSpeeds(null, state.process_ultrafast_override);
    server.cancelAndReapActivePrompt(state);
    if (staged_credential) |*credential| if (server.adoptFirstSignIn(state, effective_provider, credential)) {
        credential.deinit(alloc);
        staged_credential = null;
    };
    activateSession(state, .{
        .session_id = sid_copy,
        .sink = sink,
        .run_sources = nativeRunSources(state),
        .model = model_copy,
        .provider = effective_provider,
        .credential = if (staged_credential) |*credential| credential else null,
        .fast_mode = speeds.fast_mode,
        .ultrafast_mode = speeds.ultrafast_mode,
        .effort = durable.preferences.effort,
        .session_rt = session_rt,
        .mcp_host = session_host,
        .client_system_prompt = client_system_prompt,
        .workspace = if (workspace) |*binding| binding else null,
        .owed_reports = if (paged) .later else .now,
    }) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    client_system_prompt = null;
    sink_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    const pages = try sendLoadHistory(state, alloc, session_id, kind, paged);
    sendGoneCwdNotice(state, alloc, session_id, gone_cwd);
    // A paged load finds the owed reports once its newest page is out.
    if (paged) server.postOwedReports(state);
    prompt_handler.sendHeldStoreNotices(state, session_id, kind.replaysHistory());
    try notifyPendingAcceptedInputs(state, alloc, session_id);
    try sendActiveSessionInfoUpdate(state, alloc);
    try sendAvailableCommandsForState(state, alloc, session_id);

    setObserverHooks(state, observer_hooks);
    try writeLoadSessionResponse(
        state,
        alloc,
        msg,
        state.active_session.?.model,
        observer_hooks,
        pages,
    );
}

/// Adds the project's MCP servers after the request's own, and the user's profile servers too when the client sets
/// `_meta.fx.profileMcpServers`. ACP sessions otherwise use only client-supplied and approved project servers. With the
/// profile, the servers are the ones the terminal app runs: an entry fx can't read is skipped, `${VAR}` is expanded, a
/// name a terminal can't print is skipped, and the host keeps a note for each skip (`builtin_mcp.composeHostConfigs`).
/// Request entries win name collisions, and profile entries win over project entries.
fn appendMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    params_raw: ?[]const u8,
    workspace_root: []const u8,
    configs: *mcp_servers.OwnedServerConfigs,
) !void {
    var project = try loadProjectMcpConfigs(state, alloc, workspace_root);
    defer project.deinit(alloc);
    if (!profileMcpRequested(alloc, params_raw)) {
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    }
    const home = state.cfg.home_override orelse io_mod.homeDir() orelse {
        debug_trace.logf("mcp", "ACP profile MCP servers skipped reason=no_home", .{});
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    };
    const config_path = try builtin_mcp.configPathFromHome(alloc, home);
    defer alloc.free(config_path);
    var loaded: builtin_mcp.NativeConfigs = .{};
    defer loaded.deinit(alloc);
    var profile = builtin_mcp.readProfile(alloc, config_path, &loaded.diagnostics) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("mcp", "ACP profile MCP servers unavailable err={s}", .{@errorName(err)});
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    };
    defer {
        for (profile.items) |*config| config.deinit(alloc);
        profile.deinit(alloc);
    }
    var mod_configs: std.ArrayList(mcp_contract.McpServerConfig) = .empty;
    defer {
        for (mod_configs.items) |*config| config.deinit(alloc);
        mod_configs.deinit(alloc);
    }
    if (comptime mods_included) {
        mod_configs = try builtin_mcp.loadModServersForProfile(alloc, home, profile.items, &loaded.diagnostics, &loaded.mod_pins, &loaded.mods_root);
    }
    try builtin_mcp.mergeNativeConfigsWithMods(alloc, &loaded, &profile, &mod_configs, &project);
    // Read only while the servers are composed.
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    try builtin_mcp.composeHostConfigs(alloc, &loaded, configs.items.items, &inherited);
    debug_trace.logf("mcp", "ACP profile MCP servers requested count={d} notes={d}", .{ loaded.configs.items.len, loaded.diagnostics.items.len });
    const notes = try builtin_mcp.renderNotes(alloc, loaded.diagnostics.items);
    configs.setNotes(alloc, notes);
    try configs.items.appendSlice(alloc, loaded.configs.items);
    loaded.configs.clearRetainingCapacity();
    if (comptime mods_included) {
        if (configs.mod_pins) |*p| p.deinit(alloc);
        configs.mod_pins = loaded.mod_pins;
        loaded.mod_pins = null;
        if (configs.mods_root) |r| alloc.free(r);
        configs.mods_root = loaded.mods_root;
        loaded.mods_root = null;
    }
}

fn profileMcpRequested(alloc: Allocator, params_raw: ?[]const u8) bool {
    const raw = params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    return acp_types.fxMetaBool(parsed.value.object, "profileMcpServers") orelse false;
}

/// The session's project servers, which run in its workspace, and the notes for the entries fx skipped. Empty when the
/// project's choices can't be read.
fn loadProjectMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    workspace_root: []const u8,
) !project_config.WorkspaceParseResult {
    var choices = if (state.cfg.home_override) |home|
        config_runtime.loadProjectMcpChoicesFromHome(alloc, home, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("mcp", "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return .{};
        }
    else
        config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("mcp", "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return .{};
        };
    defer choices.deinit(alloc);

    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choices.choices,
    );
    errdefer workspace.deinit(alloc);
    traceAcpWorkspaceDiagnostics(workspace.diagnostics.items);
    // Project servers run in the session's workspace, which a client `cwd`
    // may have moved away from the directory fx was launched in.
    for (workspace.configs.items) |*config| {
        if (config.transport != .stdio or config.cwd != null) continue;
        config.cwd = try alloc.dupe(u8, workspace_root);
    }
    return workspace;
}

fn traceAcpWorkspaceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        var variable_buf: [160]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "ACP workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                if (diagnostic.environment_variable) |name|
                    debug_trace.terminalPreview(variable_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

fn sameSessionId(active_session_id: []const u8, requested_session_id: []const u8) bool {
    return std.mem.eql(u8, active_session_id, requested_session_id);
}

/// A load or resume of the session that is already active, under its own
/// `cwd`. The session stays open, so its subagent host and the children it
/// runs stay too: a child that works goes on, and its report reaches the
/// session as the next turn, as after `session/cancel`
/// (`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren only needs
/// the parent open while a child runs). The prompt that runs is cancelled and
/// joined first.
///
/// A kept child runs beside this thread, so what the reload sets and a child
/// reads is set under `subagent_authority_mutex`, which `runSubagentChild`
/// reads it under: the mode, the permission mode, the hook config and the MCP
/// host. A child reads its model route, credential and model catalog from its
/// own copy (`ModelRoute` in prompt.zig), so a catalog refresh, which the
/// reload skips while a subagent works, and the switches of
/// `session/set_config_option`, which replace the catalog, free nothing a
/// child reads. The rest the reload writes is atomic or under its own lock:
/// the cancel flag, and the pending outbound requests of a kept child, such as
/// an MCP elicitation, which end cancelled as they do after `session/cancel`.
///
/// A child that waits on an approval is stopped, as the reload always did,
/// since in ACP an approval reaches no client and the wait would last until
/// the child's turn ends. Its work ends interrupted and
/// owes its report. The other children go on.
///
/// What the reload may not do to a working child is destroy the MCP host its
/// tool context holds. So a session with no working subagent swaps its host
/// for the new one, as it always has, and a session with one keeps its host
/// and takes the new servers in place (`Host.reload`): a server whose config
/// is the same keeps running with its calls, and a removed or changed one
/// stops and ends its calls cancelled.
fn reloadActiveSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
    paged: bool,
    mcp_configs: *const mcp_servers.OwnedServerConfigs,
    session_host: ?*mcp_host.Host,
    session_host_owned: *bool,
    observer_hooks: ?libfx_hooks.Config,
    gone_cwd: ?[]const u8,
) !void {
    const active = &state.active_session.?;
    const session_id = active.session_id;
    server.cancelAndReapActivePrompt(state);
    if (state.cfg.allowsNativeTools()) if (state.subagent_host) |subagents| {
        const interrupted = subagents.interruptApprovalWaits();
        if (interrupted > 0) {
            debug_trace.logf("acp", "event=reload_interrupted_approval_waits session={s} count={d} reason=approval_reaches_no_client", .{ session_id, interrupted });
        }
    };
    const previous_host = active.mcp_host;
    const subagents_working = state.cfg.allowsNativeTools() and if (state.subagent_host) |subagents| !subagents.quiet() else false;
    const in_place = state.cfg.allowsAcpMcp() and subagents_working and previous_host != null;
    if (in_place) {
        debug_trace.logf("acp", "event=reload_mcp_in_place session={s} reason=subagents_working", .{session_id});
        mcp_servers.reloadHost(alloc, previous_host.?, mcp_configs) catch |err| {
            debug_trace.logf("acp", "event=reload_mcp_in_place_failed session={s} err={s}", .{ session_id, @errorName(err) });
            const message = try alloc.print("MCP servers could not be reloaded: {s}", .{@errorName(err)});
            defer alloc.free(message);
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = message,
            });
        };
    }
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!in_place) {
            active.mcp_host = session_host;
            session_host_owned.* = false;
        }
        const start = server.loadStartingMode(state, alloc);
        active.mode = start.id;
        active.permission_mode = start.permission_mode;
        active.observer_hooks = observer_hooks;
    }
    if (state.cfg.allowsAcpMcp() and !in_place) if (previous_host) |h| h.stop();
    // A session whose host did not build when it opened gets one now, as
    // every reload gave it before.
    const owed_later = paged and state.subagent_host == null;
    if (state.subagent_host == null) server.enableSubagentHostResuming(state, if (owed_later) .later else .now);
    const pages = try sendLoadHistory(state, alloc, session_id, kind, paged);
    sendGoneCwdNotice(state, alloc, session_id, gone_cwd);
    if (owed_later) server.postOwedReports(state);
    prompt_handler.sendHeldStoreNotices(state, session_id, kind.replaysHistory());
    try notifyPendingAcceptedInputs(state, alloc, session_id);
    try sendActiveSessionInfoUpdate(state, alloc);
    try sendAvailableCommandsForState(state, alloc, session_id);
    return writeLoadSessionResponse(state, alloc, msg, active.model, observer_hooks, pages);
}

/// Replays the active session's history for a load: whole, or, when the
/// client asked for pages, its newest page and the marker after it. A
/// resume replays nothing. Returns what a paged load's reply says is above
/// the newest page; for a whole replay, that a damaged line hid saved
/// turns, or null.
fn sendLoadHistory(state: *server.ServerState, alloc: Allocator, session_id: []const u8, kind: RestoreKind, paged: bool) !?history_pages.LoadPages {
    if (!kind.replaysHistory()) return null;
    if (paged and state.active_session.?.sink.readsHistoryPages()) {
        return try history_pages.sendNewestPage(state, alloc, session_id, state.active_session.?.sink);
    }
    // One map, so a recovered read can name a call from an earlier turn.
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    if (try sendActiveHistoryUpdates(state, alloc, session_id, &sources)) return .{ .damaged = true };
    return null;
}

/// The `cwd` the request names; `workspace_binding.prepare` checked that it
/// is a string.
fn requestCwd(params: std.json.Value) ?[]const u8 {
    if (params != .object) return null;
    const cwd = params.object.get("cwd") orelse return null;
    return if (cwd == .string) cwd.string else null;
}

/// Whether the open failed because no session is saved under the id, which
/// a restore whose `cwd` names no folder refuses for its `cwd`, as before.
/// The store's id check fails an id no session can have with
/// `InvalidArgument`.
fn namesNoSavedSession(err: anyerror) bool {
    return err == error.SessionNotFound or err == error.InvalidSessionId or err == error.InvalidArgument;
}

test "a restore whose cwd names no folder opens only a saved session (D112)" {
    try std.testing.expect(namesNoSavedSession(error.SessionNotFound));
    try std.testing.expect(namesNoSavedSession(error.InvalidSessionId));
    try std.testing.expect(namesNoSavedSession(error.InvalidArgument));
    try std.testing.expect(!namesNoSavedSession(error.SessionBusy));
    try std.testing.expect(!namesNoSavedSession(error.InvalidSessionFormat));
}

/// The client's `cwd` named no folder, so the session opened in the folder
/// `fx acp` started in (D112). The client reads it after the replay, as an
/// agent message, on the channel of the other restore notices.
fn sendGoneCwdNotice(state: *server.ServerState, alloc: Allocator, session_id: []const u8, gone_cwd: ?[]const u8) void {
    const cwd = gone_cwd orelse return;
    var line: std.Io.Writer.Allocating = .init(alloc);
    defer line.deinit();
    resume_folder.writeGone(&line.writer, cwd, state.launch_workspace_root) catch |err| {
        debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
        return;
    };
    sendAgentHistoryChunk(state, alloc, session_id, line.written()) catch |err| {
        debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
    };
}

/// Sets the hook config of the active session under the lock its subagents
/// read it with.
fn setObserverHooks(state: *server.ServerState, observer_hooks: ?libfx_hooks.Config) void {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    state.active_session.?.observer_hooks = observer_hooks;
}

fn writeLoadSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    model: []const u8,
    observer_hooks: ?libfx_hooks.Config,
    /// What a paged load says is above its newest page, or that a damaged
    /// line hid turns of a whole replay; null for any other.
    pages: ?history_pages.LoadPages,
) !void {
    try takeCatalogForSetupReply(state);
    var options: std.Io.Writer.Allocating = .init(alloc);
    defer options.deinit();
    var choice = activeConfigChoice(state);
    choice.model = model;
    try writeConfigOptions(&options.writer, state, choice);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"configOptions\":");
    try out.writer.writeAll(options.writer.buffered());
    try out.writer.writeAll(",\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.active_session.?.mode, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.cfg.mode_registry);
    try out.writer.writeByte('}');
    if (observer_hooks != null or pages != null) {
        try out.writer.writeAll(",\"_meta\":{\"fx\":{");
        if (observer_hooks != null) try out.writer.writeAll("\"hooksVersion\":1");
        if (pages) |value| try value.writeMetaFields(&out.writer, observer_hooks != null);
        try out.writer.writeAll("}}");
    }
    try out.writer.writeByte('}');

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    prompt_handler.sendStartupNotes(state, state.active_session.?.session_id);
    if (state.client_config_option_updates) catalog_update.afterSetupReply(state, alloc, options.writer.buffered());
}

fn freshAcpState(
    state: *server.ServerState,
    alloc: Allocator,
    workspace_root: []const u8,
) !session_codec.DurableSessionState {
    const now = io_mod.milliTimestamp();
    const id = try session_store.generateSessionId(alloc);
    errdefer alloc.free(id);
    const origin = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(origin);
    const workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(workspace);
    // The settings' pair, or fx's default: the environment's applies to every
    // run of the process, and a session never keeps it (R4.7).
    const model = try alloc.dupe(u8, state.seed_model);
    errdefer alloc.free(model);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    errdefer alloc.free(history);
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = now,
        .updated_at_ms = now,
        .conversation_language = session_runtime.ConversationLanguage.default(),
        .preferences = .{
            .provider = state.seed_provider,
            .model = model,
            // The settings' values: the environment's apply to every run of
            // the process, and a session never keeps them.
            .effort = state.configured_effort,
            .fast_mode = state.configured_fast_mode,
            .ultrafast_mode = state.configured_ultrafast_mode,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

/// A loaded wasm session's effort, Fast, and Ultrafast: the process's own,
/// from a flag or the environment, where it has one, else what the session
/// saved. Fast and Ultrafast never run together (`restoredSpeeds`).
fn restoredRunSettings(state: *const server.ServerState, saved: session_codec.DurableSessionPreferences) SavedTurnSettings {
    const speeds = saved.restoredSpeeds(state.process_fast_override, state.process_ultrafast_override);
    return .{
        .fast_mode = speeds.fast_mode,
        .ultrafast_mode = speeds.ultrafast_mode,
        .effort = state.process_effort_override orelse saved.effort,
    };
}

test "a loaded wasm session never runs Fast and Ultrafast together" {
    var model = "saved/model".*;
    const both: session_codec.DurableSessionPreferences = .{ .model = &model, .effort = .auto, .fast_mode = true, .ultrafast_mode = true };
    const Case = struct { name: []const u8, fast: ?bool, ultrafast: ?bool, want_fast: bool, want_ultrafast: bool };
    const cases = [_]Case{
        .{ .name = "no override: ultrafast wins", .fast = null, .ultrafast = null, .want_fast = false, .want_ultrafast = true },
        .{ .name = "the process's fast wins", .fast = true, .ultrafast = null, .want_fast = true, .want_ultrafast = false },
        .{ .name = "both overrides on: ultrafast wins", .fast = true, .ultrafast = true, .want_fast = false, .want_ultrafast = true },
    };
    for (cases) |case| {
        var state = server.ServerState{
            .alloc = std.testing.allocator,
            .cfg = undefined,
            .writer = jsonrpc.Writer.init(),
            .process_fast_override = case.fast,
            .process_ultrafast_override = case.ultrafast,
        };
        _ = &state;
        const restored = restoredRunSettings(&state, both);
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqual(case.want_fast, restored.fast_mode);
        try std.testing.expectEqual(case.want_ultrafast, restored.ultrafast_mode);
    }
}

/// What a saved session keeps of its own turn settings.
const SavedTurnSettings = struct {
    fast_mode: bool,
    ultrafast_mode: bool,
    effort: types.ReasoningEffort,
};

/// A resumed session's turn settings: the server's, with the speeds and
/// effort the session saved.
fn sessionTurnSettings(state: *const server.ServerState, saved: SavedTurnSettings) server.AgentTurnSettings {
    var settings = state.turn_settings;
    settings.fast_mode = saved.fast_mode;
    settings.ultrafast_mode = saved.ultrafast_mode;
    settings.effort = saved.effort;
    return settings;
}

const SessionActivation = struct {
    session_id: []u8,
    sink: session_sink.SessionSink,
    run_sources: server.RunSources,
    model: []u8,
    provider: model_provider.ProviderId,
    credential: ?*credentials.Credential = null,
    fast_mode: bool,
    ultrafast_mode: bool,
    effort: types.ReasoningEffort,
    session_rt: session_runtime.SessionRuntime,
    mcp_host: ?*mcp_host.Host = null,
    /// Owned client prompt. The session takes it over on success; the caller
    /// frees it when activation fails.
    client_system_prompt: ?[]u8 = null,
    /// Workspace named by the request's `cwd`, installed once the previous
    /// session is released. Left empty after a successful activation.
    workspace: ?*workspace_binding.Binding = null,
    /// When its subagent host posts the reports its log owes.
    owed_reports: server.OwedReports = .now,
};

/// Returns the owned persisted client prompt of a restored session, or an
/// empty slice when it has none. A stored prompt that cannot be read fails
/// the restore instead of running the session without the client's
/// instructions.
fn restoredClientSystemPrompt(
    alloc: Allocator,
    sink: session_sink.SessionSink,
) error{ OutOfMemory, ClientSystemPromptUnreadable }![]u8 {
    const text = sink.savedClientPrompt(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf(
                "acp",
                "client system prompt unreadable session={s} err={s}",
                .{ sink.id() orelse "", @errorName(err) },
            );
            return error.ClientSystemPromptUnreadable;
        },
    };
    return text orelse &.{};
}

fn activateSession(state: *server.ServerState, activation: SessionActivation) !void {
    server.stopSubagentsForSwitch(state);
    try server.releaseActiveSession(state);
    const client_system_prompt: []u8 = activation.client_system_prompt orelse &.{};
    if (activation.workspace) |binding| try workspace_binding.commit(state, binding);
    if (activation.credential) |credential| {
        server.supersedeStartupCredential(state);
        server.adoptServerCredential(state, credential);
    }
    const start = server.loadStartingMode(state, state.alloc);
    // Nothing after this load can fail before the session takes ownership.
    const tool_identities = try activation.sink.restoreToolIdentities(state.alloc);
    state.active_session = .{
        .session_id = activation.session_id,
        .sink = activation.sink,
        .run_sources = activation.run_sources,
        .client_system_prompt = client_system_prompt,
        .tool_identities = tool_identities,
        .model = activation.model,
        .provider = activation.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .turn_settings = sessionTurnSettings(state, .{
            .fast_mode = activation.fast_mode,
            .ultrafast_mode = activation.ultrafast_mode,
            .effort = activation.effort,
        }),
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = activation.session_rt,
        .mcp_host = activation.mcp_host,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    // The session lives in `state.active_session` until the next switch,
    // which closes its store first (`releaseActiveSession`).
    state.active_session.?.sink.watchTurns(&state.active_session.?.turn_marks);
    server.enableSubagentHostResuming(state, activation.owed_reports);
}

/// A v2 storage fault as one sentence after `what`, such as "Session could
/// not be loaded: the disk is full"; null for any other error.
pub fn v2StorageFaultMessage(comptime what: []const u8, err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => what ++ ": permission denied",
        error.ReadOnlyFileSystem => what ++ ": the disk is read-only",
        error.NoSpaceLeft => what ++ ": the disk is full",
        error.FileTooBig => what ++ ": a file-size limit was reached",
        else => null,
    };
}

test "a v2 storage fault reads as its cause, and other errors have no such message" {
    try std.testing.expectEqualStrings("Session could not be loaded: permission denied", v2StorageFaultMessage("Session could not be loaded", error.AccessDenied).?);
    try std.testing.expectEqualStrings("Session could not be saved: the disk is read-only", v2StorageFaultMessage("Session could not be saved", error.ReadOnlyFileSystem).?);
    try std.testing.expectEqualStrings("Session could not be saved: the disk is full", v2StorageFaultMessage("Session could not be saved", error.NoSpaceLeft).?);
    try std.testing.expectEqualStrings("Session could not be saved: a file-size limit was reached", v2StorageFaultMessage("Session could not be saved", error.FileTooBig).?);
    try std.testing.expect(v2StorageFaultMessage("Session could not be loaded", error.SessionBusy) == null);
}

/// A v2 store's notice that converting a v1 session is slow, sent while the
/// session opens, so the client is told why (`prompt.sendStoreNotice`).
const ConversionNotice = struct {
    state: *server.ServerState,
    session_id: []const u8,
    replays_history: bool,

    fn emit(context: ?*anyopaque, text: []const u8) void {
        const notice: *ConversionNotice = @ptrCast(@alignCast(context.?));
        prompt_handler.sendStoreNotice(notice.state, notice.session_id, text, notice.replays_history);
    }
};

fn handleLoadFailure(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
    err: anyerror,
) !void {
    debug_trace.logf(
        "acp",
        "session operation=load outcome=failed error={s}",
        .{@errorName(err)},
    );
    // v2 names a storage fault (D29); v1 keeps its messages below.
    if (state.sessions_v2 != null) {
        if (v2StorageFaultMessage("Session could not be loaded", err)) |message| {
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = message });
        }
    }
    if (err == error.SessionWorkspaceRebindFailed) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session workspace rebind",
        });
    }
    if (err == error.SessionBusy) {
        // The client watches the holder and loads again when it exits. A PID
        // that cannot be read leaves it out and still answers busy.
        const holder_pid = if (server.sessionsStore(state)) |store| store.holderPid(session_id) else null;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session is busy",
            .holder_pid = holder_pid,
        });
    }
    if (err == error.InvalidSessionId) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid session ID",
        });
    }
    if (err == error.OneOffSessionNotResumable) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Subagent child sessions cannot be resumed directly",
        });
    }
    if (err == error.InvalidSessionFormat or
        err == error.UnsupportedSessionSchema or
        err == error.UnsupportedSessionFormat or
        err == error.LegacySessionTooLarge or
        err == error.LegacySessionReadResourceExhausted or
        err == error.SessionAuthorityBoundaryUnavailable or
        err == error.SessionAuthorityIntentCleanupPending or
        err == error.SessionPathUnsafe or
        err == error.DurablePathUnsafe)
    {
        // A v1 session that can't be converted says why (D61).
        if (state.sessions_v2) |*store| if (err == error.InvalidSessionFormat) if (store.conversionProblem()) |problem| {
            const message = try alloc.print("Session could not be loaded (InvalidSessionFormat): {s}", .{problem});
            defer alloc.free(message);
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = message });
        };
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session could not be loaded",
        });
    }
    return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session not found",
    });
}

pub fn handleListSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    var params_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(params_arena);
    const params = parseListSessionsParams(params_arena.allocator(), msg) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    // No store lists as no sessions.
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    return listV2Sessions(state, alloc, msg, v2_store, params);
}

/// Every v1 root of one listing, read once for all its pages. A connection keeps at most one.
/// The next `session/list` that reaches it reuses or replaces it, and the connection's end frees it.
/// It is a snapshot, so a v1 session deleted during a listing still shows on its later pages.
pub const SessionListing = struct {
    v1_roots: session_adapter.V1Roots,
    next_updated_at_ms: i64,
    /// Owned.
    next_id: []u8,

    pub fn deinit(listing: *SessionListing, alloc: Allocator) void {
        listing.v1_roots.deinit(alloc);
        alloc.free(listing.next_id);
        listing.* = undefined;
    }

    fn continuesAt(listing: *const SessionListing, continuation: session_store.ResumableSessionContinuation) bool {
        return listing.next_updated_at_ms == continuation.updated_at_ms and std.mem.eql(u8, listing.next_id, continuation.id);
    }
};

/// The v1 roots for one page: the kept read when `continuation` names its
/// page, else a fresh read. Any other kept listing is freed. The caller owns
/// the result.
fn takeV1Roots(
    state: *server.ServerState,
    v2_store: *session_adapter.Store,
    continuation: ?session_store.ResumableSessionContinuation,
) !session_adapter.V1Roots {
    const held = state.session_listing;
    state.session_listing = null;
    if (held) |listing| {
        if (continuation) |position| {
            if (listing.continuesAt(position)) {
                debug_trace.logf("acp", "session operation=list v1_roots=reused", .{});
                state.alloc.free(listing.next_id);
                return listing.v1_roots;
            }
        }
        const reason: []const u8 = if (continuation == null) "new_listing" else "other_cursor";
        debug_trace.logf("acp", "session operation=list v1_roots=dropped reason={s}", .{reason});
        var stale = listing;
        stale.deinit(state.alloc);
    }
    debug_trace.logf("acp", "session operation=list v1_roots=read", .{});
    return session_adapter.readV1Roots(v2_store, state.alloc);
}

/// `session/list` on v2, paged as v1 pages it: newest first, one
/// workspace when `cwd` is given, and only what follows the cursor.
fn listV2Sessions(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    v2_store: *session_adapter.Store,
    params: ListSessionsParams,
) !void {
    // Matched as v1 matches it: exactly, after trailing slashes.
    const cwd = if (params.cwd) |value| session_store_paths.normalizeWorkspaceRoot(value) else null;
    var v1_roots = takeV1Roots(state, v2_store, params.continuation) catch |err| {
        debug_trace.logf("acp", "session operation=list outcome=failed backend=v2 error={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    var kept = false;
    defer if (!kept) v1_roots.deinit(state.alloc);
    var page = session_adapter.listPageWithV1Roots(v2_store, alloc, &v1_roots, cwd, params.continuation, session_store.session_list_default_limit) catch |err| {
        debug_trace.logf("acp", "session operation=list outcome=failed backend=v2 error={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    defer page.deinit(alloc);
    if (page.has_more and page.summaries.items.len > 0) {
        const last = page.summaries.items[page.summaries.items.len - 1];
        const next_id = try state.alloc.dupe(u8, last.id);
        state.session_listing = .{ .v1_roots = v1_roots, .next_updated_at_ms = last.updated_at_ms, .next_id = next_id };
        kept = true;
    }
    try writeSessionPage(state, alloc, msg, page.summaries.items, page.has_more);
}

fn writeSessionPage(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    summaries: []const session_store.SessionSummary,
    has_more: bool,
) !void {
    var next_cursor_buf: [session_store.list_cursor_max_bytes]u8 = undefined;
    const next_cursor = if (has_more and summaries.len > 0)
        try session_store.formatListCursor(&next_cursor_buf, .{
            .updated_at_ms = summaries[summaries.len - 1].updated_at_ms,
            .id = summaries[summaries.len - 1].id,
        })
    else
        null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"sessions\":[");
    var wrote_session = false;
    for (summaries) |summary| {
        const workspace_root = summary.workspace_root orelse {
            debug_trace.logf(
                "acp",
                "session operation=list outcome=omitted id={s} reason=workspace_unknown",
                .{summary.id},
            );
            continue;
        };
        if (!std.Io.Dir.path.isAbsolute(workspace_root)) {
            debug_trace.logf(
                "acp",
                "session operation=list outcome=omitted id={s} reason=workspace_not_absolute",
                .{summary.id},
            );
            continue;
        }
        if (wrote_session) try out.writer.writeAll(",");
        wrote_session = true;
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(summary.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(workspace_root, &out.writer);
        if (summary.title) |title| {
            try out.writer.writeAll(",\"title\":");
            try writeJsonStr(title, &out.writer);
        }
        if (try formatIso8601(alloc, summary.updated_at_ms)) |iso| {
            defer alloc.free(iso);
            try out.writer.writeAll(",\"updatedAt\":");
            try writeJsonStr(iso, &out.writer);
        }
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("]");
    if (next_cursor) |cursor| {
        try out.writer.writeAll(",\"nextCursor\":");
        try writeJsonStr(cursor, &out.writer);
    }
    try out.writer.writeAll("}");

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

const ListSessionsParams = struct {
    cwd: ?[]const u8 = null,
    continuation: ?session_store.ResumableSessionContinuation = null,
};

fn parseListSessionsParams(
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !ListSessionsParams {
    const raw = msg.params_raw orelse return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidParams;
    if (parsed.value != .object) return error.InvalidParams;
    var result = ListSessionsParams{};
    if (parsed.value.object.get("cwd")) |cwd| {
        if (cwd != .null) {
            if (cwd != .string or !std.Io.Dir.path.isAbsolute(cwd.string)) {
                return error.InvalidParams;
            }
            result.cwd = cwd.string;
        }
    }
    if (parsed.value.object.get("cursor")) |cursor| {
        if (cursor != .null) {
            if (cursor != .string) return error.InvalidParams;
            result.continuation = session_store.parseListCursor(cursor.string) catch
                return error.InvalidParams;
        }
    }
    return result;
}

/// Sends the active session's whole history as updates. Returns whether a
/// damaged line hid saved turns.
fn sendActiveHistoryUpdates(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
) !bool {
    const active = &state.active_session.?;
    var scratch = std.heap.ArenaAllocator.init(state.alloc);
    defer scratch.deinit();
    // Every saved turn, not only those in memory. A journal folds its events
    // into memory when it opens, so memory holds its whole history.
    if (active.sink.keeps(.saved_history)) {
        const Visitor = struct {
            state: *server.ServerState,
            alloc: Allocator,
            session_id: []const u8,
            sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
            scratch: *std.heap.ArenaAllocator,

            pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
                try sendHistoryTurnAsUpdates(.{ .state = self.state, .scratch = self.scratch }, self.alloc, self.session_id, self.sources, turn);
            }

            /// Receives each saved compaction's `compaction_count` from the
            /// log (and any unemitted held summary after a damaged line).
            pub fn compaction(self: *@This(), number: usize) !void {
                try sendCompactionHistory(.{ .state = self.state, .scratch = self.scratch }, self.alloc, self.session_id, number);
            }
        };
        var visitor = Visitor{ .state = state, .alloc = alloc, .session_id = session_id, .sources = sources, .scratch = &scratch };
        // The session is already active, so a damaged line must not fail
        // the load (D41). The replay stops at it, and the turns the session
        // holds after it follow, each once (D39).
        return active.sink.visitHistoryWithHeld(alloc, active.session_rt.agent.history.items, &visitor);
    }
    for (active.session_rt.agent.history.items) |turn| {
        try sendHistoryTurnAsUpdates(.{ .state = state, .scratch = &scratch }, alloc, session_id, sources, turn);
    }
    return false;
}

/// Where replayed history goes: to the client as each update is made, or
/// into a history page that is still being built.
const HistoryOut = struct {
    state: *server.ServerState,
    page: ?*history_pages.Updates = null,
    /// Where a replay of many turns builds each turn's replay frames: one
    /// arena over the server's allocator that `sendExecutionHistory` clears
    /// after each turn. The frames of one turn can be many times the updates
    /// they make, so a replay without it keeps every turn's frames until it
    /// ends. One arena for the whole replay, not one per turn, so the
    /// backing allocator is not asked for new blocks on each turn.
    scratch: ?*std.heap.ArenaAllocator = null,

    /// One `session/update`'s params. `message_id` names the message the
    /// update is a chunk of when the next update may be a chunk of it too.
    fn send(out: HistoryOut, alloc: Allocator, params: []const u8, message_id: ?[]const u8) !void {
        if (out.page) |page| return page.add(params, message_id);
        try out.state.writer.writeNotification(alloc, "session/update", params);
    }
};

/// What a replay's scratch arena keeps between turns. Most turns' frames fit,
/// so the replay asks its allocator for no new blocks after the first turns;
/// a bigger turn's blocks go back when it ends.
const replay_scratch_kept_bytes = 1024 * 1024;

pub fn sendHistoryTurnAsUpdates(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    turn: types.HistoryTurn,
) !void {
    switch (turn) {
        .assistant => |assistant| try sendUserHistoryTurn(out, alloc, session_id, assistant.user),
        .interrupted => |interrupted| try sendUserHistoryTurn(out, alloc, session_id, interrupted.user),
        .compacted_summary => |summary| return sendCompactionHistory(out, alloc, session_id, summary.compaction_count),
    }

    switch (turn) {
        .assistant => |assistant| {
            try sendExecutionHistory(out, alloc, session_id, sources, assistant.execution);
            try sendAgentHistoryChunkTo(out, alloc, session_id, assistant.assistant);
        },
        .interrupted => |i| {
            try sendExecutionHistory(out, alloc, session_id, sources, i.execution);
            if (i.assistant) |assistant| try sendAgentHistoryChunkTo(out, alloc, session_id, assistant);
            if (i.steering_handoff) return;
            try sendAgentHistoryChunkTo(
                out,
                alloc,
                session_id,
                session_runtime.interruptedTurnNotice(i).body,
            );
        },
        .compacted_summary => {},
    }
}

fn sendUserHistoryTurn(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    user: types.UserTurn,
) !void {
    // A turn the terminal app sent to resume an interrupted request replays
    // as the line it showed, not as fx's note to the model.
    if (std.mem.eql(u8, user.text, session_runtime.resumed_request_prompt)) {
        return sendAgentHistoryChunkTo(out, alloc, session_id, session_runtime.resumed_request_notice.body);
    }
    // A turn a subagent's report or message started is not the user's
    // words, so it never replays as theirs; the agent's reply still does.
    if (user.author != .user) {
        debug_trace.logf("acp", "history replay skipped non-user prompt author={s} bytes={d}", .{ @tagName(user.author), user.text.len });
        return;
    }
    var message_id: acp_types.MessageIdBuffer = undefined;
    const stable_message_id = acp_types.generateMessageId(&message_id);
    if (user.text.len > 0) {
        try sendUserHistoryChunk(out, alloc, session_id, stable_message_id, user.text);
    }
    for (user.images) |attachment| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, attachment, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf(
                "acp",
                "image history replay omitted id={d} err={s}",
                .{ attachment.id, @errorName(err) },
            );
            var unavailable: [96]u8 = undefined;
            const notice = try std.mem.print(
                &unavailable,
                "Image #{d} unavailable",
                .{attachment.id},
            );
            try sendUserHistoryChunk(out, alloc, session_id, stable_message_id, notice);
            continue;
        };
        defer snapshot.deinit(alloc);
        var buffer: std.Io.Writer.Allocating = .init(alloc);
        defer buffer.deinit();
        try buffer.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &buffer.writer);
        try buffer.writer.writeAll(",\"update\":");
        try acp_types.writeUserImageChunk(
            &buffer.writer,
            stable_message_id,
            snapshot.media_type,
            snapshot.bytes,
        );
        try buffer.writer.writeAll("}");
        try out.send(alloc, buffer.writer.buffered(), stable_message_id);
    }
}

fn sendUserHistoryChunk(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    message_id: []const u8,
    text: []const u8,
) !void {
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    try buffer.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &buffer.writer);
    try buffer.writer.writeAll(",\"update\":");
    try acp_types.writeUserMessageChunk(
        &buffer.writer,
        message_id,
        text,
    );
    try buffer.writer.writeAll("}");
    try out.send(alloc, buffer.writer.buffered(), message_id);
}

/// A saved compaction, replayed as one `completed` update (`compaction-<N>`)
/// for a client that advertised ACP v1 `session.compaction`. A manual
/// compaction replays between the turns it separated; an in-turn compaction
/// replays immediately before the finished turn that triggered it because
/// replay emits each turn as a unit. Never sends the summary text, and ignores
/// zero (open-cut notes).
pub fn sendCompactionHistory(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    number: usize,
) !void {
    if (!out.state.client_compaction or number == 0) return;
    var id: acp_types.CompactionIdBuffer = undefined;
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    try buffer.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &buffer.writer);
    try buffer.writer.writeAll(",\"update\":");
    try acp_types.writeCompactionUpdate(&buffer.writer, try acp_types.writeCompactionId(&id, number), .completed, null);
    try buffer.writer.writeAll("}");
    try out.send(alloc, buffer.writer.buffered(), null);
}

fn sendExecutionHistory(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    execution: types.ExecutionMemory,
) !void {
    if (execution.isEmpty()) return;
    const state = out.state;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const frames_arena = out.scratch orelse &arena_state;
    defer if (out.scratch) |scratch| {
        _ = scratch.reset(.{ .retain_with_limit = replay_scratch_kept_bytes });
    };
    const frames = try planExecutionReplay(
        frames_arena.allocator(),
        tool_call_presentation.activeToolRegistry(state),
        activeSessionHost(state),
        if (state.active_session) |*active| &active.tool_identities else null,
        .{
            .alloc = alloc,
            .workspace_root = if (state.active_session) |*active| active.workspace_root else state.workspace_root,
            .sources = sources,
            .note_read_misses = out.page != null,
        },
        execution,
    );
    for (frames) |frame| {
        switch (frame) {
            .assistant_text => |text| try sendAgentHistoryChunkTo(out, alloc, session_id, text),
            .steering_text => |text| {
                // A subagent's report a boundary took is not the user's
                // message, so it isn't replayed as one.
                if (agent_frame.isFrame(text)) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=subagent_frame bytes={d}", .{text.len});
                    continue;
                }
                // fx's resume notice is not the user's words: it replays as
                // the notice the terminal app shows.
                if (std.mem.eql(u8, text, turn_continuation.resume_notice)) {
                    try sendAgentHistoryChunkTo(out, alloc, session_id, session_runtime.resumed_request_notice.body);
                    continue;
                }
                // Nor is fx's own prompt to a stalled turn.
                if (recovery_prompt.fromSaved(text) != null) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=recovery_prompt bytes={d}", .{text.len});
                    continue;
                }
                try sendSteeringHistoryChunk(out, alloc, session_id, text);
            },
            .tool_call => |call| try sendHistoryToolCall(out, alloc, session_id, call),
        }
    }
}

const ReplayToolCall = struct {
    final_title: ?[]const u8 = null,
    id: []const u8,
    name: []const u8,
    title: []const u8,
    meta: acp_types.ToolCallMeta,
    kind: acp_types.ToolCallKind,
    status: acp_types.ToolCallStatus,
    raw_input: ?std.json.Value,
    content_text: ?[]const u8,
    /// A `read_tool_result` row whose saved output no earlier call of the
    /// replay saved, when the replay notes such rows.
    read_miss: ?ReadMiss = null,
};

/// A read row a history page titles without the call that saved its output,
/// which an older page may hold. Borrows from the frame's arena.
pub const ReadMiss = struct {
    handle: []const u8,
    /// The call as the history holds it, to title the row again.
    call: types.ToolCall,
};

const ReplayFrame = union(enum) {
    assistant_text: []const u8,
    /// A steering message the turn absorbed, replayed where it was inserted.
    steering_text: []const u8,
    tool_call: ReplayToolCall,
};

fn replayStatus(result: ?types.PersistedToolResult) acp_types.ToolCallStatus {
    const r = result orelse return .pending;
    return switch (r.status) {
        .success => .completed,
        .failure => .failed,
    };
}

fn findToolResultIndex(results: []const types.PersistedToolResult, call_id: []const u8) ?usize {
    for (results, 0..) |result, i| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return i;
    }
    return null;
}

/// Calls whose saved output later replayed reads name, kept across the turns
/// of one replay.
const ReplaySources = struct {
    alloc: Allocator,
    workspace_root: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    /// Notes each read row whose saved output no earlier call saved: a
    /// history page replays from its own start, not the log's.
    note_read_misses: bool = false,
};

pub fn planToolCallFrame(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    session_host: ?*mcp_host.Host,
    identities: ?*tool_call_identities.Record,
    replay_sources: ReplaySources,
    replayed_call: types.ToolCall,
    result: ?types.PersistedToolResult,
) !ReplayToolCall {
    var call = replayed_call;
    if (result) |saved| call.toolbox_entry = toolbox.savedEntry(call, saved);
    call.resolved_display_target = try runtime_tool_presentation.readToolResultDisplayTarget(
        arena,
        registry,
        call,
        replay_sources.sources,
    );
    const read_miss: ?ReadMiss = if (replay_sources.note_read_misses)
        try readMiss(arena, registry, replay_sources.sources, replayed_call)
    else
        null;
    if (result) |saved| try replay_sources.sources.record(
        replay_sources.alloc,
        registry,
        replay_sources.workspace_root,
        call,
        saved,
    );
    // A toolbox run replays as the tool it ran, as it was shown live.
    var shown = try tool_call_presentation.shownCall(arena, call);
    const name = tool_call_presentation.acpToolName(shown.name);
    // MCP identity comes from the live catalog, or from the identity recorded
    // when the session made the call; it is never guessed from the exposed
    // name.
    const mcp_target = try tool_call_presentation.mcpTarget(registry, arena, shown);
    const mcp_identity = if (mcp_target) |target|
        (if (session_host) |h| try h.catalog.toolIdentity(arena, target) else null) orelse
            if (identities) |record| try record.lookup(arena, target) else null
    else
        null;
    // Older sessions may have no recorded identity. A display hint must not populate MCP metadata.
    if (mcp_identity == null) if (mcp_target) |target| if (session_host) |h| {
        if (types.isMcpToolName(target)) shown.mcp_server_hint = mcp_tool_words.serverHint(target, try h.catalog.serverNames(arena));
    };
    const presentation = try tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
    const final_title = if (result) |saved| blk: {
        const action = try tool_call_presentation.progressAction(arena, shown, mcp_identity, presentation.title) orelse break :blk null;
        break :blk try tool_call_presentation.finalTitle(arena, action, if (saved.status == .success) .completed else .failed);
    } else null;
    const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(arena, shown.name, shown.arguments_json);
    // Parsed with the arena and returned in the frame; no deinit, the caller's
    // arena frees it in bulk.
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        arena,
        masked_arguments,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{
        .id = call.id,
        .name = name,
        .title = presentation.title,
        .final_title = final_title,
        .meta = presentation.meta,
        .kind = tool_call_presentation.mapToolKind(name),
        .status = replayStatus(result),
        .raw_input = if (parsed) |p| p.value else null,
        // Result content follows the same unmasked tool-update content
        // contract as the live path, escapes stripped as there
        // (`prompt.AcpContext.sendToolCallFinal`); only arguments are masked
        // for display (redactToolArgumentsJson).
        .content_text = if (result) |r| blk: {
            const content = if (r.status == .failure) (r.display_output orelse r.output) else r.output;
            if (content.len == 0) break :blk null;
            const text = try tool_call_presentation.shellUpdateContentText(arena, call.name, content) orelse
                try tool_call_presentation.toolUpdateContentText(arena, r.status == .failure, content);
            break :blk try prompt_handler.stripAnsiAlloc(arena, text);
        } else null,
        .read_miss = read_miss,
    };
}

/// `call` as a miss when it reads a saved output that `sources` has no call for.
fn readMiss(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    sources: *const runtime_tool_presentation.ReplayedSavedOutputSources,
    call: types.ToolCall,
) !?ReadMiss {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .read_tool_result) return null;
    const handle = (try read_result_presentation.requestedHandle(arena, call.arguments_json)) orelse return null;
    if ((try sources.find(arena, handle)) != null) return null;
    return .{ .handle = handle, .call = call };
}

pub fn activeSessionHost(state: *server.ServerState) ?*mcp_host.Host {
    if (comptime host_target.is_wasm) return null;
    if (!state.cfg.allowsAcpMcp()) return null;
    const session = if (state.active_session) |*active| active else return null;
    return session.mcp_host;
}

/// Maps a persisted execution memory onto the same session/update frame
/// sequence the live prompt path emits: interleaved assistant text plus one
/// tool_call announcement (and final tool_call_update) per tool call, with
/// absorbed steering replayed where the turn took it in.
/// The returned frames borrow from `execution` and `arena`; the caller owns
/// the slice and must free it with the arena.
fn planExecutionReplay(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    session_host: ?*mcp_host.Host,
    identities: ?*tool_call_identities.Record,
    replay_sources: ReplaySources,
    execution: types.ExecutionMemory,
) ![]ReplayFrame {
    var frames: std.ArrayList(ReplayFrame) = .empty;
    var steering_index = try appendSteeringReplay(arena, &frames, execution.steering, 0, 0);
    for (execution.tool_steps, 0..) |step, step_index| {
        if (step.assistant) |assistant| {
            if (assistant.len > 0) try frames.append(arena, .{ .assistant_text = assistant });
        }
        const matched = try arena.alloc(bool, step.tool_results.len);
        @memset(matched, false);
        for (step.tool_calls) |call| {
            const result: ?types.PersistedToolResult = if (findToolResultIndex(step.tool_results, call.id)) |i| blk: {
                matched[i] = true;
                break :blk step.tool_results[i];
            } else null;
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, registry, session_host, identities, replay_sources, call, result) });
        }
        // Results without a surviving call record (e.g. trimmed history) still
        // replay as completed frames so the transcript stays faithful.
        for (step.tool_results, 0..) |result, i| {
            if (matched[i]) continue;
            const call: types.ToolCall = .{
                .id = result.tool_call_id,
                .name = result.tool_name,
                .arguments_json = "{}",
            };
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, registry, session_host, identities, replay_sources, call, result) });
        }
        steering_index = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, step_index + 1);
    }
    // Entries past the last step still replay, in order, rather than vanish.
    _ = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, null);
    // `execution.context_notes`, `execution.runtime_context`, the toolbox
    // records and `execution.turn_effort` never replay: they are fx's context
    // for the model, not messages of the conversation (D93, D94, D103, D106).
    return frames.toOwnedSlice(arena);
}

/// Appends the steering entries recorded after `completed_steps` tool steps
/// (every remaining entry when null), each preceded by the assistant text the
/// turn had streamed before absorbing it. Returns the next unreplayed index.
fn appendSteeringReplay(
    arena: Allocator,
    frames: *std.ArrayList(ReplayFrame),
    steering: []const types.PersistedSteering,
    start: usize,
    completed_steps: ?usize,
) !usize {
    var index = start;
    while (index < steering.len) : (index += 1) {
        const entry = steering[index];
        if (completed_steps) |count| if (entry.after_tool_step_count != count) break;
        if (entry.assistant_prefix) |prefix| {
            if (prefix.len > 0) try frames.append(arena, .{ .assistant_text = prefix });
        }
        if (entry.text.len > 0) try frames.append(arena, .{ .steering_text = entry.text });
    }
    return index;
}

fn sendHistoryToolCall(
    out: HistoryOut,
    alloc: Allocator,
    session_id: []const u8,
    call: ReplayToolCall,
) !void {
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    try writeHistoryToolCallParams(&buffer.writer, session_id, call);
    if (out.page) |page| if (call.read_miss) |miss| try page.noteReadMiss(miss);
    try out.send(alloc, buffer.writer.buffered(), null);
    if (call.status == .pending) return;
    buffer.clearRetainingCapacity();
    try buffer.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &buffer.writer);
    try buffer.writer.writeAll(",\"update\":");
    try acp_types.writeTitledToolCallUpdate(&buffer.writer, call.id, call.status, call.content_text, null, call.final_title);
    try buffer.writer.writeAll("}");
    try out.send(alloc, buffer.writer.buffered(), null);
}

/// The params of a replayed call's `tool_call` update.
pub fn writeHistoryToolCallParams(w: *std.Io.Writer, session_id: []const u8, call: ReplayToolCall) !void {
    try w.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, w);
    try w.writeAll(",\"update\":");
    try acp_types.writeToolCall(w, call.id, call.name, call.title, call.kind, .pending, call.raw_input, call.meta);
    try w.writeAll("}");
}

/// Replays absorbed steering. The original request ID is not persisted, so the
/// frame carries a null `requestId`.
fn sendSteeringHistoryChunk(out: HistoryOut, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    var message_id: acp_types.MessageIdBuffer = undefined;
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    try buffer.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &buffer.writer);
    try buffer.writer.writeAll(",\"update\":");
    try acp_types.writeSteeringUserMessageChunk(
        &buffer.writer,
        acp_types.generateMessageId(&message_id),
        text,
        null,
        null,
    );
    try buffer.writer.writeAll("}");
    try out.send(alloc, buffer.writer.buffered(), null);
}

fn sendAgentHistoryChunk(state: *server.ServerState, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    return sendAgentHistoryChunkTo(.{ .state = state }, alloc, session_id, text);
}

/// An agent message on replay loses its escapes, as the live one does
/// (`AcpContext.sendAgentTextPart`).
fn sendAgentHistoryChunkTo(out: HistoryOut, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    const plain = try prompt_handler.stripAnsiAlloc(alloc, text);
    defer if (plain.ptr != text.ptr) alloc.free(plain);
    const chunk = acp_types.ChunkText.of(plain) orelse return;
    var message_id: acp_types.MessageIdBuffer = undefined;
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    try buffer.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &buffer.writer);
    try buffer.writer.writeAll(",\"update\":");
    try acp_types.writeAgentMessageChunk(
        &buffer.writer,
        acp_types.generateMessageId(&message_id),
        chunk,
    );
    try buffer.writer.writeAll("}");
    try out.send(alloc, buffer.writer.buffered(), null);
}

fn formatPendingInputsNotice(alloc: Allocator, texts: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_adapter.writeUndeliveredPromptPrefix(&out.writer, texts.len);
    try out.writer.writeAll(":");
    // Each prompt loses its escapes before fx's line breaks follow it, so a
    // link or an escape that one leaves open never takes them or the next
    // prompt when the notice is sent (`sendAgentHistoryChunkTo`).
    for (texts) |text| {
        const plain = try prompt_handler.stripAnsiAlloc(alloc, text);
        defer if (plain.ptr != text.ptr) alloc.free(plain);
        try out.writer.writeAll("\n\n");
        try out.writer.writeAll(plain);
    }
    return out.toOwnedSlice();
}

/// Reports pending accepted prompts on load/resume through `agent_message_chunk`
/// (same channel as `interruptedTurnNotice`), then marks them withdrawn so they
/// are never sent to the model or re-reported.
fn notifyPendingAcceptedInputs(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
) !void {
    const active = if (state.active_session) |*value| value else return;
    var reader = active.sink.pendingInputsReader() orelse return;
    defer reader.deinit();
    // In-place ACP reloads reuse the open handle after prior withdrawals at higher seqs.
    reader.up_to_seq = null;
    var pending = reader.read(alloc, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=pending_accepted_inputs_read_failed surface=acp err={s}", .{@errorName(err)});
            const notice = try session_adapter.formatPendingRestoreFailedNotice(alloc, err);
            defer alloc.free(notice);
            sendAgentHistoryChunk(state, alloc, session_id, notice) catch |send_err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(send_err)});
            };
            return;
        },
    };
    defer pending.deinit(alloc);
    if (pending.ids.len == 0 and pending.unreadable_ids.len == 0) return;

    if (pending.ids.len > 0) {
        if (formatPendingInputsNotice(alloc, pending.texts)) |notice| {
            defer alloc.free(notice);
            sendAgentHistoryChunk(state, alloc, session_id, notice) catch |err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
            };
        } else |err| {
            debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
        }
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (pending.ids.len > 0) {
        active.sink.inputsWithdrawn(pending.ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={s}", .{ pending.ids.len, @errorName(err) });
        };
    }
    if (pending.unreadable_ids.len > 0) {
        active.sink.inputsWithdrawn(pending.unreadable_ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_unreadable_failed surface=acp count={d} err={s}", .{ pending.unreadable_ids.len, @errorName(err) });
        };
    }
}

fn writeAvailableCommandsArray(w: *std.Io.Writer, state: *const server.ServerState) !void {
    if (comptime host_target.is_wasm) {
        try w.writeAll("[]");
        return;
    }
    if (state.cfg.minimalKernel()) {
        try w.writeAll("[]");
        return;
    }
    try std.json.Stringify.value(output_contracts.StatusSnapshot.native_acp_commands, .{}, w);
}

fn sendAvailableCommandsForState(state: *server.ServerState, alloc: Allocator, session_id: []const u8) !void {
    var commands: std.Io.Writer.Allocating = .init(alloc);
    defer commands.deinit();
    try writeAvailableCommandsArray(&commands.writer, state);
    try sendAvailableCommands(state, alloc, session_id, commands.writer.buffered());
}

fn sendAvailableCommands(state: *server.ServerState, alloc: Allocator, session_id: []const u8, commands_json: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeAvailableCommandsUpdate(&out.writer, commands_json);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionInfoUpdate(state: *server.ServerState, alloc: Allocator) !void {
    const active = if (state.active_session) |*session| session else return;
    var metadata = try session_display_metadata.deriveFromHistory(
        alloc,
        active.session_rt.agent.history.items,
    );
    defer metadata.deinit(alloc);
    const v2_info: ?session_adapter.Session.Info = try active.sink.info(alloc);
    if (v2_info) |info| if (info.title) |title| {
        metadata.deinit(alloc);
        metadata = .{ .present = true, .title = title };
    };
    const updated_at_ms = if (active.sink.wholeSessionSavedMs()) |saved_ms|
        saved_ms
    else if (v2_info) |info|
        // Not saved yet: a new session has no line before its first prompt.
        if (info.updated_ms > 0) info.updated_ms else io_mod.milliTimestamp()
    else
        io_mod.milliTimestamp();
    const updated_at = (try formatIso8601(alloc, std.math.clamp(updated_at_ms, 0, local_time.max_timestamp_ms))) orelse return error.TimestampOutOfRange;
    defer alloc.free(updated_at);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSessionInfoUpdate(&out.writer, metadata.title, updated_at);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionUsageUpdate(state: *server.ServerState, alloc: Allocator) !void {
    const active = if (state.active_session) |*session| session else return;
    const used = active.context_used.load(.acquire);
    if (used == 0) return;
    const provider_bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        provider_bundle.fallbackModelCapabilities(active.model),
    );
    const context_window = capabilities.context_window orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUsageUpdate(&out.writer, used, context_window);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// The time as ISO 8601 UTC, or null when it is outside the years 1970 to 9999.
fn formatIso8601(alloc: Allocator, timestamp_ms: i64) !?[]u8 {
    if (timestamp_ms < 0 or timestamp_ms > local_time.max_timestamp_ms) return null;
    const epoch_secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return try alloc.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

/// What the config options show as chosen.
const ConfigChoice = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    mode: []const u8,
};

/// The active session's choices, or the server's before a session opens.
pub fn activeConfigChoice(state: *const server.ServerState) ConfigChoice {
    const active = if (state.active_session) |*session| session else return .{
        .provider = state.provider,
        .model = state.selected_model,
        .mode = state.cfg.mode_registry.default_mode_id,
    };
    return .{ .provider = active.provider, .model = active.model, .mode = active.mode };
}

/// Writes the `configOptions` array from what fx holds now, for every reply
/// and update that lists them. The model option lists the loaded catalog
/// only when it is the chosen provider's; otherwise it lists the chosen model.
pub fn writeConfigOptions(w: *std.Io.Writer, state: *server.ServerState, choice: ConfigChoice) !void {
    try w.writeByte('[');
    if (comptime !host_target.is_wasm) {
        try writeProviderConfigOption(w, choice.provider, state.configured_providers.definitions);
        try w.writeAll(",");
    }
    // A reply that waited for the catalog lists it as before.
    const catalog = if (state.client_config_option_updates)
        state.capability_resolver.catalogEntriesFor(choice.provider)
    else
        state.capability_resolver.catalogEntries();
    const listed = if (catalog != null) state.capability_resolver.listedModelId(choice.model) else null;
    try writeModelConfigOption(w, choice.model, catalog, listed);
    try w.writeAll(",");
    try writeModeConfigOption(w, state.cfg.mode_registry, choice.mode);
    if (effortConfigState(state)) |config| {
        try w.writeAll(",");
        try writeEffortConfigOption(w, config.efforts, config.current);
    }
    if (fastConfigState(state)) |current| {
        try w.writeAll(",");
        try writeFastConfigOption(w, current);
    }
    if (ultrafastConfigState(state)) |current| {
        try w.writeAll(",");
        try writeUltrafastConfigOption(w, current);
    }
    try w.writeByte(']');
}

fn writeModelConfigOption(
    w: *std.Io.Writer,
    current: []const u8,
    catalog: ?[]const model_catalog.ModelCatalogEntry,
    listed: ?[]const u8,
) !void {
    try w.writeAll("{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    const entries = catalog orelse &.{};
    var wrote_current = false;
    for (entries, 0..) |entry, i| {
        const id = if (std.mem.eql(u8, entry.id, listed orelse current)) current else entry.id;
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(id, w);
        try w.writeAll("}");
        if (std.mem.eql(u8, id, current)) wrote_current = true;
    }
    if (!wrote_current) {
        if (entries.len > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(current, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(current, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn writeProviderConfigOption(
    w: *std.Io.Writer,
    current: model_provider.ProviderId,
    definitions: []const @import("../core/config/configured_provider.zig").Definition,
) !void {
    try w.writeAll("{\"id\":\"provider\",\"name\":\"Provider\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[");
    var first = true;
    for (provider_picker_catalog.visible_providers) |id| {
        try writeProviderChoice(w, &first, id.label(), provider_catalog.label(id));
    }
    if (comptime !host_target.is_wasm) {
        for (definitions) |definition| try writeProviderChoice(w, &first, definition.id, definition.id);
    }
    try w.writeAll("]}");
}

fn writeProviderChoice(w: *std.Io.Writer, first: *bool, value: []const u8, name: []const u8) !void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try w.writeAll("{\"value\":");
    try writeJsonStr(value, w);
    try w.writeAll(",\"name\":");
    try writeJsonStr(name, w);
    try w.writeAll("}");
}

fn writeModeConfigOption(
    w: *std.Io.Writer,
    registry: mode_registry.Registry,
    current: []const u8,
) !void {
    try w.writeAll("{\"id\":\"mode\",\"name\":\"Session Mode\",\"description\":\"Controls how the agent requests permission\",\"category\":\"mode\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        // ACP leaves extra value fields to `_meta`.
        try w.writeAll(",\"_meta\":{\"fx\":{\"permissionMode\":");
        // ACP clients may read this field, so it keeps the original names,
        // including `yolo` for full access, which settings no longer save.
        try writeJsonStr(@tagName(mode.permission_mode), w);
        try w.writeAll("}}}");
    }
    try w.writeAll("]}");
}

fn writeModesArray(w: *std.Io.Writer, registry: mode_registry.Registry) !void {
    try w.writeAll("[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

const EffortConfigState = struct {
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
};

/// Reasoning-effort selector state for the active session, or null when the
/// active model advertises no effort options (matching the TUI, which hides
/// the effort picker for those models).
pub fn effortConfigState(state: *server.ServerState) ?EffortConfigState {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (capabilities.reasoning_efforts.len == 0) return null;
    return .{ .efforts = capabilities.reasoning_efforts, .current = active.turn_settings.effort };
}

/// Active-session Fast selector state. Like the CLI's speed picker, the option
/// is exposed only when the active model offers a Fast lane.
fn fastConfigState(state: *server.ServerState) ?bool {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!capabilities.supports_fast_mode) return null;
    return active.turn_settings.fast_mode;
}

fn writeFastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"fast\",\"name\":\"Fast Mode\",\"description\":\"Uses the model's fast lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

test "writeFastConfigOption produces an off/on select with the current value" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeFastConfigOption(&out.writer, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const option = parsed.value.object;
    try std.testing.expectEqualStrings("fast", option.get("id").?.string);
    try std.testing.expectEqualStrings("true", option.get("currentValue").?.string);
    const choices = option.get("options").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), choices.len);
    try std.testing.expectEqualStrings("false", choices[0].object.get("value").?.string);
    try std.testing.expectEqualStrings("true", choices[1].object.get("value").?.string);
}

/// Active-session ultrafast selector state. The option is exposed only where
/// `model_capabilities.ultrafastSupported` allows Ultrafast.
fn ultrafastConfigState(state: *server.ServerState) ?bool {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!model_capabilities.ultrafastSupported(capabilities, active.provider, active.model)) return null;
    return active.turn_settings.ultrafast_mode;
}

fn writeUltrafastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"ultrafast\",\"name\":\"Ultrafast Mode\",\"description\":\"Uses the model's ultrafast Gateway lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

pub fn effortSupportedBy(efforts: model_capabilities.ReasoningEffortOptions, effort: types.ReasoningEffort) bool {
    if (effort == .auto) return true;
    for (efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

fn writeEffortConfigOption(
    w: *std.Io.Writer,
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
) !void {
    // The select shows the level the model runs at: a saved effort the model
    // does not list shows the level it fits to, so the value is always one of
    // the model's own options (`model_capabilities.effectiveEffortIn`).
    const runs_at = model_capabilities.effectiveEffortIn(efforts.slice(), current);
    try w.writeAll("{\"id\":\"effort\",\"name\":\"Reasoning Effort\",\"description\":\"Controls how much the model thinks before responding\",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(runs_at.label(), w);
    try w.writeAll(",\"options\":[{\"value\":\"auto\",\"name\":\"default\"}");
    for (efforts.slice()) |effort| {
        try w.writeAll(",{\"value\":");
        try writeJsonStr(effort.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(effort.displayLabel(), w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

test "writeEffortConfigOption produces thought_level select with auto first" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    });
    try writeEffortConfigOption(&out.writer, efforts, .literal("high"));
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"effort\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"category\":\"thought_level\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"high\"") != null);
    const auto_index = std.mem.find(u8, items, "\"value\":\"auto\"").?;
    const low_index = std.mem.find(u8, items, "\"value\":\"low\"").?;
    try std.testing.expect(auto_index < low_index);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("select", parsed.value.object.get("type").?.string);
}

test "effortSupportedBy accepts auto and advertised names only" {
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    });
    try std.testing.expect(effortSupportedBy(efforts, .auto));
    try std.testing.expect(effortSupportedBy(efforts, .literal("high")));
    try std.testing.expect(!effortSupportedBy(efforts, .literal("max")));
}

test "writeEffortConfigOption shows the level an unadvertised current effort fits to, among the model's own options" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("xhigh"),
    });
    try writeEffortConfigOption(&out.writer, efforts, .literal("max"));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("xhigh", parsed.value.object.get("currentValue").?.string);
    const options = parsed.value.object.get("options").?.array;
    try std.testing.expectEqual(@as(usize, 3), options.items.len);
    for (options.items) |option| try std.testing.expect(!std.mem.eql(u8, "max", option.object.get("value").?.string));
}

test "session/list reads back the cursor it writes for a session at any time, either end of i64 included" {
    const times = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -1, 0, 1, 1_792_257_545_742, std.math.maxInt(i64) };
    const ids = [_][]const u8{ "a", "cb1PK0RGxCmY", "v1-tie_b.c", text_utils.repeat("b", 255) };
    for (times) |time| for (ids) |id| {
        var cursor_buf: [session_store.list_cursor_max_bytes]u8 = undefined;
        const cursor = try session_store.formatListCursor(&cursor_buf, .{ .updated_at_ms = time, .id = id });
        var params_buf: [400]u8 = undefined;
        var msg: jsonrpc.Message = .{ .params_raw = try std.mem.print(&params_buf, "{{\"cursor\":\"{s}\"}}", .{cursor}) };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const position = (try parseListSessionsParams(arena.allocator(), &msg)).continuation.?;
        try std.testing.expectEqual(time, position.updated_at_ms);
        try std.testing.expectEqualStrings(id, position.id);
    };
}

test "formatIso8601 produces valid format" {
    const alloc = std.testing.allocator;
    const result = (try formatIso8601(alloc, 1700000000000)) orelse return error.TestUnexpectedResult;
    defer alloc.free(result);
    try std.testing.expect(result.len > 0);
    try std.testing.expect(std.mem.endsWith(u8, result, "Z"));
    try std.testing.expect(std.mem.find(u8, result, "T") != null);
}

test "formatIso8601 produces known timestamp" {
    const alloc = std.testing.allocator;
    const result = (try formatIso8601(alloc, 0)) orelse return error.TestUnexpectedResult;
    defer alloc.free(result);
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", result);
}

test "formatIso8601 has no value outside 1970 to 9999 and keeps 9999-12-31" {
    const alloc = std.testing.allocator;
    try std.testing.expect((try formatIso8601(alloc, -1)) == null);
    try std.testing.expect((try formatIso8601(alloc, local_time.max_timestamp_ms + 1)) == null);
    try std.testing.expect((try formatIso8601(alloc, std.math.maxInt(i64))) == null);
    const last = (try formatIso8601(alloc, local_time.max_timestamp_ms)) orelse return error.TestUnexpectedResult;
    defer alloc.free(last);
    try std.testing.expectEqualStrings("9999-12-31T23:59:59Z", last);
}

test "provider option lists the catalog providers in order, then configured connections" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const definitions = [_]@import("../core/config/configured_provider.zig").Definition{.{
        .id = "remote",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1",
        .auth = .none,
    }};
    try writeProviderConfigOption(&out.writer, .google, &definitions);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("google", parsed.value.object.get("currentValue").?.string);
    const expected = if (comptime host_target.is_wasm)
        &[_][2][]const u8{ .{ "gateway", "Vercel AI Gateway" }, .{ "codex", "Codex subscription" } }
    else
        &[_][2][]const u8{
            .{ "gateway", "Vercel AI Gateway" },
            .{ "google", "Google" },
            .{ "codex", "Codex subscription" },
            .{ "grok", "Grok subscription" },
            .{ "remote", "remote" },
        };
    const options = parsed.value.object.get("options").?.array.items;
    try std.testing.expectEqual(expected.len, options.len);
    for (expected, options) |want, option| {
        try std.testing.expectEqualStrings(want[0], option.object.get("value").?.string);
        try std.testing.expectEqualStrings(want[1], option.object.get("name").?.string);
    }
}

// ACP clients take the first option with category `model` as the model
// picker (`tests/tla/acp/AcpConfigCategories.tla` ModelPickerFirst).
test "only the model option uses the model config category" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("[");
    try writeProviderConfigOption(&out.writer, .gateway, &.{});
    try out.writer.writeAll(",");
    try writeModelConfigOption(&out.writer, "example/model", null, null);
    try out.writer.writeAll(",");
    try writeFastConfigOption(&out.writer, true);
    try out.writer.writeAll(",");
    try writeUltrafastConfigOption(&out.writer, false);
    try out.writer.writeAll("]");
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    const expected = [_]struct { id: []const u8, category: []const u8 }{
        .{ .id = "provider", .category = "model_config" },
        .{ .id = "model", .category = "model" },
        .{ .id = "fast", .category = "model_config" },
        .{ .id = "ultrafast", .category = "model_config" },
    };
    try std.testing.expectEqual(expected.len, parsed.value.array.items.len);
    for (expected, parsed.value.array.items) |want, item| {
        try std.testing.expectEqualStrings(want.id, item.object.get("id").?.string);
        try std.testing.expectEqualStrings(want.category, item.object.get("category").?.string);
    }
}

test "writeModelConfigOption produces valid json with single model fallback" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "gpt-4", null, null);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"model\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"gpt-4\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"value\":\"gpt-4\"") != null);
}

test "writeModelConfigOption includes all cached model ids" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-opus-4.6"), .model_type = @constCast("language") },
        .{ .id = @constCast("openai/gpt-4o"), .model_type = @constCast("language") },
        .{ .id = @constCast("xai/grok-3"), .model_type = @constCast("language") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "openai/gpt-4o", &entries, null);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"openai/gpt-4o\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "anthropic/claude-opus-4.6") != null);
    try std.testing.expect(std.mem.find(u8, items, "openai/gpt-4o") != null);
    try std.testing.expect(std.mem.find(u8, items, "xai/grok-3") != null);
}

test "writeModelConfigOption appends current model when not in cached list" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-opus-4.6"), .model_type = @constCast("language") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "custom/my-model", &entries, null);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"custom/my-model\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "anthropic/claude-opus-4.6") != null);
    try std.testing.expect(std.mem.find(u8, items, "custom/my-model") != null);
}

test "writeModeConfigOption produces valid json with all modes" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModeConfigOption(&out.writer, test_session_mode_registry, "inspect");
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"mode\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"inspect\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"review\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"inspect\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"permissionMode\":\"ask\"") != null);
}

test "writeModesArray preserves supplied registry order" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModesArray(&out.writer, test_session_mode_registry);
    const items = out.writer.buffered();
    try std.testing.expect(items[0] == '[');
    try std.testing.expect(items[items.len - 1] == ']');
    const review_index = std.mem.find(u8, items, "\"review\"") orelse return error.TestExpectedEqual;
    const inspect_index = std.mem.find(u8, items, "\"inspect\"") orelse return error.TestExpectedEqual;
    try std.testing.expect(review_index < inspect_index);
}

test "ACP load recognizes the retained active session exactly" {
    try std.testing.expect(sameSessionId(
        "release.2026.06",
        "release.2026.06",
    ));
    try std.testing.expect(!sameSessionId(
        "release.2026.06",
        "release.2026",
    ));
}

test "ACP load of the active session keeps its subagent host and the session it appends to" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-output.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const active = &state.active_session.?;
    _ = server.applySessionMode(state.cfg.mode_registry, active, "review");
    const subagents = state.subagent_host.?;
    const children = state.subagent_v2_children.?;
    const parent = active.sink.v2;

    for ([_]struct { method: []const u8, handler: *const fn (*server.ServerState, Allocator, *jsonrpc.Message) anyerror!void }{
        .{ .method = "session/load", .handler = handleLoadSession },
        .{ .method = "session/resume", .handler = handleResumeSession },
    }, 0..) |request, index| {
        var params: std.Io.Writer.Allocating = .init(arena);
        defer params.deinit();
        try params.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(active.session_id, &params.writer);
        try params.writer.writeAll(",\"mcpServers\":[]}");
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 2) },
            .method = request.method,
            .params_raw = params.writer.buffered(),
        };
        try request.handler(&state, arena, &msg);

        // The host, its children, and the session they append to are the ones that were there.
        try std.testing.expect(state.subagent_host.? == subagents);
        try std.testing.expect(state.subagent_v2_children.? == children);
        try std.testing.expect(state.active_session.?.sink.v2 == parent);
        // What a reload always did still happens: the mode starts over.
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            state.active_session.?.mode,
        );
        _ = server.applySessionMode(state.cfg.mode_registry, &state.active_session.?, "review");
    }

    // A session whose host did not build when it opened gets one on a reload, as it always did.
    server.disableSubagentHost(&state);
    try std.testing.expect(state.subagent_host == null);
    try std.testing.expect(state.subagent_v2_children == null);
    var params: std.Io.Writer.Allocating = .init(arena);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(state.active_session.?.session_id, &params.writer);
    try params.writer.writeAll(",\"mcpServers\":[]}");
    var again = jsonrpc.Message{
        .id = .{ .integer = 4 },
        .method = "session/load",
        .params_raw = params.writer.buffered(),
    };
    try handleLoadSession(&state, arena, &again);
    const rebuilt = state.subagent_host orelse return error.TestUnexpectedResult;
    try std.testing.expect(state.subagent_v2_children != null);
    try std.testing.expect(state.active_session.?.sink.v2 == parent);
    // It is wired to the live server: a report a child posts reaches this session's queue.
    try std.testing.expect(rebuilt.report_sink.?.context == @as(?*anyopaque, @ptrCast(&state)));
}

test "the ACP server's end awaits a cancel marker that a session's end only asked to stop (RULES R3.9)" {
    // The end of the last session that watches a cancel only asks the marker to stop, so a libfx host that
    // destroys its engine relies on this end to keep no marker task.
    const cancel_marker = @import("../core/session/cancel_marker.zig");
    const alloc = std.testing.allocator;
    cancel_marker.resetForTest();
    defer cancel_marker.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "end.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena_state.allocator(), workspace, capture);

    // A stopped marker whose scan still waits, until the server's end awaits it.
    const awaits_seen = cancel_marker.leaveStoppedMarkerForTest();
    try std.testing.expectEqual(@as(u32, 1), cancel_marker.markersRunningForTest());
    const io = io_mod.getIo();
    var letter = try io.concurrent(cancel_marker.letGoOnceAwaitedForTest, .{awaits_seen});
    state.deinit();
    try std.testing.expect(letter.await(io));
    try std.testing.expectEqual(@as(u32, 0), cancel_marker.markersRunningForTest());
}

test "ACP history excludes typed summaries without filtering original user text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    try sendTestHistoryTurn(&state, arena, "session-1", .{ .compacted_summary = .{
        .summary = @constCast("internal summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } });
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));

    const original = "Explain <context_handoff> without hiding my question.";
    try sendTestHistoryTurn(&state, arena, "session-1", .{ .assistant = .{
        .user = .{ .text = @constCast(original) },
        .assistant = @constCast("original reply"),
    } });
    var file = try tmp.dir.openFile(io_mod.getIo(), "history.jsonl", .{});
    defer file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &file, 16 * 1024);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, original) != null);
    try std.testing.expect(std.mem.find(u8, captured, "original reply") != null);
    try std.testing.expect(std.mem.find(u8, captured, "internal summary") == null);
}

test "ACP history replays saved compactions as completed compaction_update without summary only when session.compaction is advertised" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history-compaction.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();
    state.client_compaction = true;

    // Synthetic open-cut notes have compaction_count 0 and must not replay.
    try sendTestHistoryTurn(&state, arena, "session-1", .{ .compacted_summary = .{
        .summary = @constCast("open cut note"),
        .removed_turn_count = 0,
        .compaction_count = 0,
    } });
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));

    try sendTestHistoryTurn(&state, arena, "session-1", .{ .compacted_summary = .{
        .summary = @constCast("internal summary"),
        .removed_turn_count = 4,
        .compaction_count = 3,
    } });
    var file = try tmp.dir.openFile(io_mod.getIo(), "history-compaction.jsonl", .{});
    defer file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &file, 16 * 1024);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-3\",\"status\":\"completed\"}") != null);
    try std.testing.expect(std.mem.find(u8, captured, "internal summary") == null);
}

test "ACP interrupted history replay hides model-only abort context" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-interrupted-history.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());

    {
        var state = try initAcpSessionTestState(arena, workspace, capture);
        defer state.deinit();
        var completed_tool_names = [_][]u8{@constCast("read_file")};
        try sendTestHistoryTurn(&state, arena, "session-1", .{ .interrupted = .{
            .user = .{ .text = @constCast("inspect the project") },
            .completed_tool_names = completed_tool_names[0..],
        } });
        try capture.sync(io_mod.getIo());
    }

    var captured_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "acp-interrupted-history.jsonl",
        .{},
    );
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 16 * 1024);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, captured, "Interrupted by user after completing") == null);
    try std.testing.expect(std.mem.find(u8, captured, "<turn_aborted>") == null);
}

test "ACP history replays a resumed request as its line, not fx's note" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-resumed-history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    {
        var state = try initAcpSessionTestState(arena, workspace, capture);
        defer state.deinit();
        try sendTestHistoryTurn(&state, arena, "session-1", .{ .assistant = .{
            .user = .{ .text = try arena.dupe(u8, session_runtime.resumed_request_prompt) },
            .assistant = try arena.dupe(u8, "RESUMED_ANSWER"),
        } });
    }

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "user_message_chunk") == null);
    try std.testing.expect(std.mem.find(u8, captured, "session_resumed") == null);
    const line = std.mem.find(u8, captured, session_runtime.resumed_request_notice.body).?;
    try std.testing.expect(std.mem.find(u8, captured[line..], "RESUMED_ANSWER") != null);
}

test "ACP history replays a resume notice in steering as fx's notice, not the user's words" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-resume-notice.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var steering = [_]types.PersistedSteering{.{
        .text = @constCast(turn_continuation.resume_notice),
        .after_tool_step_count = 0,
    }};
    {
        var state = try initAcpSessionTestState(arena, workspace, capture);
        defer state.deinit();
        try sendTestHistoryTurn(&state, arena, "session-1", .{ .assistant = .{
            .user = .{ .text = try arena.dupe(u8, "work") },
            .assistant = try arena.dupe(u8, "DONE_ANSWER"),
            .execution = .{ .steering = &steering },
        } });
    }

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, turn_continuation.resume_notice) == null);
    try std.testing.expect(std.mem.find(u8, captured, session_runtime.resumed_request_notice.body) != null);
    try std.testing.expect(std.mem.find(u8, captured, "DONE_ANSWER") != null);
}

fn readCaptured(capture_file: *std.Io.File, alloc: Allocator) ![]u8 {
    try capture_file.sync(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, capture_file, 1024 * 1024);
}

test "ACP history replay emits structured tool call frames" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_read_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" },
        .{ .id = "call_write_1", .name = "write_file", .arguments_json = "{\"path\":\"out.txt\",\"content\":\"done\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_read_1"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("<content>readme text</content>"),
            .output_bytes = 27,
            .stored_output_bytes = 27,
        },
        .{
            .tool_call_id = @constCast("call_write_1"),
            .tool_name = @constCast("write_file"),
            .status = .failure,
            .output = @constCast("permission denied"),
            .output_bytes = 17,
            .stored_output_bytes = 17,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Let me inspect those files."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    try sendTestHistoryTurn(&state, arena, "session-1", .{ .assistant = .{
        .user = .{ .text = @constCast("read and write") },
        .assistant = @constCast("All done."),
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);

    try std.testing.expect(std.mem.find(u8, captured, "Previous tool execution") == null);
    try std.testing.expect(std.mem.find(u8, captured, "Let me inspect those files.") != null);
    try std.testing.expect(std.mem.find(u8, captured, "All done.") != null);

    const announce_read = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_read_1\"").?;
    const announce_write = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_write_1\"").?;
    const finish_read = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_read_1\"").?;
    const finish_write = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_write_1\"").?;
    try std.testing.expect(announce_read < finish_read);
    try std.testing.expect(announce_write < finish_write);
    try std.testing.expect(announce_read < announce_write);

    try std.testing.expect(std.mem.find(u8, captured, "\"name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"kind\":\"read\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"rawInput\":{\"path\":\"README.md\"}") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"status\":\"completed\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "readme text") != null);
    try std.testing.expect(std.mem.find(u8, captured, "permission denied") != null);
}

test "ACP history replay leaves resultless tool calls pending" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_orphan", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..] }};
    try sendTestHistoryTurn(&state, arena, "session-1", .{ .interrupted = .{
        .user = .{ .text = @constCast("inspect") },
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_orphan\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\"") == null);
    try std.testing.expect(std.mem.find(u8, captured, "Previous tool execution") == null);
}

test "ACP history replay redacts sensitive tool arguments" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_secret", .name = "run_command", .arguments_json = "{\"command\":\"echo ok\",\"api_key\":\"sk-live-secret\"}" },
    };
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_secret"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};
    try sendTestHistoryTurn(&state, arena, "session-1", .{ .assistant = .{
        .user = .{ .text = @constCast("run it") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "sk-live-secret") == null);
    try std.testing.expect(std.mem.find(u8, captured, "[REDACTED]") != null);
}

test "execution replay plan interleaves assistant text and orphan results" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var calls = [_]types.ToolCall{
        .{ .id = "call_a", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_a"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("alpha"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        },
        .{
            .tool_call_id = @constCast("call_orphaned"),
            .tool_name = @constCast("write_file"),
            .status = .failure,
            .output = @constCast("denied"),
            .output_bytes = 6,
            .stored_output_bytes = 6,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("working"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(arena);
    const frames = try planExecutionReplay(
        arena,
        @import("../builtins/tools.zig").registry,
        null,
        null,
        .{ .alloc = arena, .workspace_root = "/workspace", .sources = &sources },
        .{ .tool_steps = steps[0..] },
    );
    try std.testing.expectEqual(@as(usize, 3), frames.len);
    try std.testing.expectEqualStrings("working", frames[0].assistant_text);
    try std.testing.expectEqualStrings("call_a", frames[1].tool_call.id);
    try std.testing.expectEqual(acp_types.ToolCallStatus.completed, frames[1].tool_call.status);
    try std.testing.expectEqual(acp_types.ToolCallKind.read, frames[1].tool_call.kind);
    try std.testing.expectEqualStrings("alpha", frames[1].tool_call.content_text.?);
    try std.testing.expectEqualStrings("call_orphaned", frames[2].tool_call.id);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, frames[2].tool_call.status);
    try std.testing.expect(frames[2].tool_call.raw_input != null);
}

fn sendTestHistoryTurn(state: *server.ServerState, alloc: Allocator, session_id: []const u8, turn: types.HistoryTurn) !void {
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    return sendHistoryTurnAsUpdates(.{ .state = state }, alloc, session_id, &sources, turn);
}

test "execution replay titles reads with the call whose saved output they read" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const replay = "fx-command-replay-0123.bin";
    var run_calls = [_]types.ToolCall{
        .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}" },
    };
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("{\"exit_code\":0}"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .command_output_replay = .{ .available = .{ .handle = replay, .framed_bytes = 64 } },
    }};
    var read_calls = [_]types.ToolCall{
        .{ .id = "read", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}" },
    };
    var read_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("read"),
        .tool_name = @constCast("read_tool_result"),
        .status = .success,
        .output = @constCast("error: x"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = run_calls[0..], .tool_results = run_results[0..] },
        .{ .tool_calls = read_calls[0..], .tool_results = read_results[0..] },
    };

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    const registry = @import("../builtins/tools.zig").registry;
    const replay_sources: ReplaySources = .{ .alloc = alloc, .workspace_root = "/workspace", .sources = &sources };
    const frames = try planExecutionReplay(arena, registry, null, null, replay_sources, .{ .tool_steps = steps[0..] });
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqualStrings("Searching zig build test output for \"error:\"", frames[1].tool_call.title);

    // A later turn replayed with the same sources still names the command.
    var later_calls = [_]types.ToolCall{
        .{ .id = "later", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\"}}" },
    };
    var later_steps = [_]types.ToolExecutionStep{.{ .tool_calls = later_calls[0..] }};
    const later = try planExecutionReplay(arena, registry, null, null, replay_sources, .{ .tool_steps = later_steps[0..] });
    try std.testing.expectEqualStrings("Reading more output from zig build test", later[0].tool_call.title);
}

test "ACP load titles a read with the call from an earlier turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    const replay = "fx-command-replay-0123.bin";
    var run_calls = [_]types.ToolCall{
        .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}" },
    };
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("{\"exit_code\":0}"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .command_output_replay = .{ .available = .{ .handle = replay, .framed_bytes = 64 } },
    }};
    var run_steps = [_]types.ToolExecutionStep{.{ .tool_calls = run_calls[0..], .tool_results = run_results[0..] }};
    var read_calls = [_]types.ToolCall{
        .{ .id = "read", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}" },
    };
    var read_steps = [_]types.ToolExecutionStep{.{ .tool_calls = read_calls[0..] }};

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(arena);
    try sendHistoryTurnAsUpdates(.{ .state = &state }, arena, "session-1", &sources, .{ .assistant = .{
        .user = .{ .text = @constCast("run the tests") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = run_steps[0..] },
    } });
    try sendHistoryTurnAsUpdates(.{ .state = &state }, arena, "session-1", &sources, .{ .assistant = .{
        .user = .{ .text = @constCast("find the failure") },
        .assistant = @constCast("found it"),
        .execution = .{ .tool_steps = read_steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "Searching zig build test output for \\\"error:\\\"") != null);
}

test "a history page keeps each turn's replay frames only while it makes that turn's updates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state_arena = std.heap.ArenaAllocator.init(alloc);
    defer state_arena.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(state_arena.allocator(), workspace, capture);
    defer state.deinit();

    // Each call's arguments hold 64 fields, which its frame parses whole.
    var arguments: std.Io.Writer.Allocating = .init(alloc);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"path\":\"src/main.zig\"");
    for (0..64) |field| try arguments.writer.print(",\"field_{d}\":\"value\"", .{field});
    try arguments.writer.writeAll("}");
    var calls = [_]types.ToolCall{.{ .id = "read", .name = "read_file", .arguments_json = arguments.written() }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..] }};

    // One turn, then 200, into a page arena as `history_pages.replayRegion`
    // builds a page, with its scratch arena for the frames.
    const Peaks = struct { page: usize, scratch: usize, sent: usize };
    var peaks: [2]Peaks = undefined;
    for ([_]usize{ 1, 200 }, &peaks) |turns, *peak| {
        var page_live: testing_allocator.LiveBytes = .{ .child = alloc };
        var page_arena = std.heap.ArenaAllocator.init(page_live.allocator());
        defer page_arena.deinit();
        var scratch_live: testing_allocator.LiveBytes = .{ .child = alloc };
        var scratch = std.heap.ArenaAllocator.init(scratch_live.allocator());
        defer scratch.deinit();
        const pa = page_arena.allocator();
        var updates: history_pages.Updates = .{ .alloc = pa };
        var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
        defer sources.deinit(pa);
        for (0..turns) |_| try sendHistoryTurnAsUpdates(.{ .state = &state, .page = &updates, .scratch = &scratch }, pa, "session-1", &sources, .{ .assistant = .{
            .user = .{ .text = @constCast("read it") },
            .assistant = @constCast("done"),
            .execution = .{ .tool_steps = steps[0..] },
        } });
        try std.testing.expectEqual(3 * turns, updates.items.items.len);
        var sent: usize = 0;
        for (updates.items.items) |update| sent += update.params.len;
        peak.* = .{ .page = page_live.peak, .scratch = scratch_live.peak, .sent = sent };
    }
    // Past the updates, the page arena holds each one's write buffer and its
    // list's earlier copies: about three times what was sent. Each frame's
    // parsed arguments held there too would be about eighty times.
    try std.testing.expect(peaks[1].page < 5 * peaks[1].sent);
    // The scratch arena holds one turn's frames at a time, however many
    // turns the page replays.
    try std.testing.expect(peaks[1].scratch < 2 * peaks[0].scratch);
}

test "ACP load and resume of a session another open holds are busy at once and name the holder's PID" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-busy.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    const requests = [_]struct { method: []const u8, handler: *const fn (*server.ServerState, Allocator, *jsonrpc.Message) anyerror!void }{
        .{ .method = "session/load", .handler = handleLoadSession },
        .{ .method = "session/resume", .handler = handleResumeSession },
    };
    var elapsed_ms: [requests.len]i64 = undefined;
    {
        var state = try initAcpSessionTestState(arena, workspace_path, capture);
        defer state.deinit();
        state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

        var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
        try handleNewSession(&state, arena, &new_msg);
        try state.active_session.?.sink.v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("hold me") },
            .assistant = @constCast("held"),
        } }, types.ConversationLanguage.default());
        const sid = try arena.dupe(u8, state.active_session.?.session_id);
        try server.releaseActiveSession(&state);

        // Its own open of the lock file holds the flock, as another fx does.
        const holder = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);
        defer holder.close();

        var params: std.Io.Writer.Allocating = .init(arena);
        defer params.deinit();
        try params.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(sid, &params.writer);
        try params.writer.writeAll(",\"mcpServers\":[]}");
        for (requests, 0..) |request, index| {
            var msg = jsonrpc.Message{ .id = .{ .integer = @intCast(index + 2) }, .method = request.method, .params_raw = params.writer.buffered() };
            const started = std.Io.Timestamp.now(io_mod.getIo(), .awake).toMilliseconds();
            try request.handler(&state, arena, &msg);
            elapsed_ms[index] = std.Io.Timestamp.now(io_mod.getIo(), .awake).toMilliseconds() - started;
            try std.testing.expect(state.active_session == null);
        }
        try capture.sync(io_mod.getIo());
    }
    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-busy.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    defer alloc.free(captured);
    for (elapsed_ms, 0..) |ms, index| {
        // A request that waited the default 2 s for the lock would take that long.
        try std.testing.expect(ms < 1000);
        const want = try alloc.print("\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"Session is busy\",\"data\":{{\"_meta\":{{\"fx\":{{\"holderPid\":{d}}}}}}}}}", .{ index + 2, std.c.getpid() });
        defer alloc.free(want);
        try std.testing.expect(std.mem.find(u8, captured, want) != null);
    }
}

test "a busy answer leaves data out when the holder's PID cannot be read" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-busy-no-pid.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    {
        var state = try initAcpSessionTestState(arena, workspace_path, capture);
        defer state.deinit();
        state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

        var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
        try handleNewSession(&state, arena, &new_msg);
        try state.active_session.?.sink.v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("hold me") },
            .assistant = @constCast("held"),
        } }, types.ConversationLanguage.default());
        const sid = try arena.dupe(u8, state.active_session.?.session_id);
        try server.releaseActiveSession(&state);

        // The lock is free by the time the PID is read: the holder just exited.
        var free_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/load" };
        try handleLoadFailure(&state, arena, &free_msg, sid, error.SessionBusy);
        // The PID read fails: here the session is not in the store.
        var missing_msg = jsonrpc.Message{ .id = .{ .integer = 3 }, .method = "session/load" };
        try handleLoadFailure(&state, arena, &missing_msg, "no-such-session", error.SessionBusy);

        // The holder's lock file names no PID.
        const holder = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);
        defer holder.close();
        const lock_path = try std.Io.Dir.path.join(alloc, &.{ "home", ".fx", "sessions", "v2", sid, "lock" });
        defer alloc.free(lock_path);
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = lock_path, .data = "not-a-pid" });
        var params: std.Io.Writer.Allocating = .init(arena);
        defer params.deinit();
        try params.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(sid, &params.writer);
        try params.writer.writeAll(",\"mcpServers\":[]}");
        var load_msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/load", .params_raw = params.writer.buffered() };
        try handleLoadSession(&state, arena, &load_msg);
        try std.testing.expect(state.active_session == null);
        try capture.sync(io_mod.getIo());
    }
    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-busy-no-pid.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    defer alloc.free(captured);
    for ([_]u8{ 2, 3, 4 }) |id| {
        const want = try alloc.print("\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"Session is busy\"}}}}\n", .{id});
        defer alloc.free(want);
        try std.testing.expect(std.mem.find(u8, captured, want) != null);
    }
    try std.testing.expect(std.mem.find(u8, captured, "holderPid") == null);
}

test "the history replay sends no empty agent chunk" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(arena);
    // A turn that answered with no text of its own.
    try sendHistoryTurnAsUpdates(.{ .state = &state }, arena, "session-1", &sources, .{ .assistant = .{
        .user = .{ .text = @constCast("list the files") },
        .assistant = @constCast(""),
    } });
    // Every other replay sender passes the same function.
    try sendAgentHistoryChunk(&state, arena, "session-1", "");

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "\"sessionUpdate\":\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "agent_message_chunk") == null);
}

test "ACP load maps one-off child denial to invalid params" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-one-off-error.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    {
        var state = try initAcpSessionTestState(arena, workspace, capture);
        defer state.deinit();
        var msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/load",
        };
        try handleLoadFailure(
            &state,
            arena,
            &msg,
            "child-session",
            error.OneOffSessionNotResumable,
        );
        try std.testing.expect(state.active_session == null);
        try capture.sync(io_mod.getIo());
    }
    var captured_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "acp-one-off-error.jsonl",
        .{},
    );
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 4096);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "\"code\":-32602") != null);
    try std.testing.expect(std.mem.find(
        u8,
        captured,
        "Subagent child sessions cannot be resumed directly",
    ) != null);
}

const AcpSessionTestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*AcpSessionTestHome {
        const self = try alloc.create(AcpSessionTestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *AcpSessionTestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn gatherNoopContextForTest(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopStaticContextForTest(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContextForTest(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

const test_session_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.acp_session_context",
    .gather_project_context_fn = gatherNoopContextForTest,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContextForTest,
    .append_transient_fn = appendNoopTransientContextForTest,
} };

const test_session_modes = [_]mode_registry.ModeSpec{
    .{ .id = "review", .name = "Review", .description = "Review changes" },
    .{ .id = "inspect", .name = "Inspect", .description = "Inspect a workspace" },
};

const test_session_mode_registry = mode_registry.Registry{
    .default_mode_id = "inspect",
    .modes = test_session_modes[0..],
};

/// AI Gateway's catalog with a fetch that fails at once, as on a runner with
/// no network. Session requests in these tests still refresh the catalog,
/// but never reach AI Gateway (R7.3), and no load outlives its test.
const OfflineTestCatalog = struct {
    var fetch_count = std.atomic.Value(usize).init(0);

    fn fetch(_: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        _ = fetch_count.fetchAdd(1, .monotonic);
        return .{ .failure = .{ .category = .transport } };
    }
};

const acp_session_test_bundle = bundle: {
    var catalog = test_builtin_gateway.model_catalog_provider;
    catalog.fetch_fn = OfflineTestCatalog.fetch;
    // A catalog that reports no connection loads on the caller's thread
    // (`CapabilityResolver.loadWithin`).
    catalog.reports_connection = false;
    var gateway_bundle = test_builtin_gateway.provider_bundle;
    gateway_bundle.model_catalog = catalog;
    break :bundle gateway_bundle;
};

fn acpSessionTestConfig() server.Config {
    return .{
        .default_model = "test/model",
        .default_agent_step_limit = 8,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1/unused",
        .gateway_models_path = "/v1/models",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(acp_session_test_bundle),
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{ .system_prompt = "test" },
        .ignored_list_entries = &.{},
        .max_list_entries = 100,
        .max_read_file_bytes = 64 * 1024,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 64 * 1024,
        .max_tool_result_bytes = 64 * 1024,
        .max_history_turns = 100,
        .context_registry = test_session_context_registry,
        .mode_registry = test_session_mode_registry,
    };
}

/// A server state for tests that load sessions, writing what it sends to `capture`.
pub fn initAcpSessionTestState(
    alloc: Allocator,
    workspace_root: []const u8,
    capture: std.Io.File,
) !server.ServerState {
    const workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(workspace);
    const api_key = try alloc.dupe(u8, "test-key");
    errdefer alloc.free(api_key);
    const selected_model = try alloc.dupe(u8, "test/model");
    errdefer alloc.free(selected_model);
    const configured_model = try alloc.dupe(u8, "test/model");
    errdefer alloc.free(configured_model);
    // What a new session keeps, as `initialize` sets it from startup.
    const seed_model = try alloc.dupe(u8, "test/model");
    errdefer alloc.free(seed_model);

    return .{
        .alloc = alloc,
        .cfg = acpSessionTestConfig(),
        .writer = .{ .stdout = capture },
        .workspace_root = workspace,
        .api_key = api_key,
        .credential_source = .ai_gateway_api_key,
        .selected_model = selected_model,
        .configured_model = configured_model,
        .seed_model = seed_model,
        .agent_step_limit = 8,
    };
}

test "ACP session tests refresh the model catalog without AI Gateway" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-output.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);
    var msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    const fetches_before = OfflineTestCatalog.fetch_count.load(.monotonic);
    try handleNewSession(&state, arena, &msg);

    try std.testing.expectEqual(fetches_before + 1, OfflineTestCatalog.fetch_count.load(.monotonic));
    try std.testing.expectEqual(
        @as(?model_catalog.FailureCategory, .transport),
        state.capability_resolver.downFailure(),
    );
}

test "ACP session/new on a reader with no file to wait on, as libfx's, answers before the catalog and sends its update after the reply" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    // The catalog answers only once the test saw the reply.
    const HeldCatalog = struct {
        released: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, a: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            input.connected.?.store(true, .release);
            const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } };
            self.released.waitTimeout(io_mod.getIo(), limit) catch return .{ .failure = .{ .category = .runtime } };
            var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
            errdefer model_catalog.freeModelCatalog(a, &entries);
            for ([_][]const u8{ "test/model", "test/later-model" }) |id| {
                const owned_id = try a.dupe(u8, id);
                errdefer a.free(owned_id);
                const model_type = try a.dupe(u8, "language");
                errdefer a.free(model_type);
                try entries.append(a, .{ .id = owned_id, .model_type = model_type });
            }
            return .{ .catalog = entries };
        }
    };
    // Every line fx writes; the reply releases the catalog.
    const Capture = struct {
        bytes: std.ArrayList(u8) = .empty,
        alloc: Allocator,
        catalog: *HeldCatalog,

        fn write(raw: ?*anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(self.alloc, line);
            if (std.mem.startsWith(u8, line, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\"")) self.catalog.released.set(io_mod.getIo());
        }
    };
    const NoInput = struct {
        fn read(_: ?*anyopaque, _: []u8) usize {
            return 0;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();
    var unused = try tmp.dir.createFile(io, "unused.jsonl", .{ .read = true });
    defer unused.close(io);

    var catalog: HeldCatalog = .{};
    // Set before `state.deinit` joins the load, so a failed check never hangs.
    defer catalog.released.set(io);
    var capture: Capture = .{ .alloc = arena, .catalog = &catalog };
    var reader = jsonrpc.Reader.initCallback(null, NoInput.read);
    defer reader.deinit();
    var state = try initAcpSessionTestState(arena, workspace_path, unused);
    defer state.deinit();
    state.cfg.provider_set.gateway.model_catalog = .{ .context = &catalog, .fetch_fn = HeldCatalog.fetch, .reports_connection = true };
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);
    state.input_reader = &reader;
    state.client_config_option_updates = true;
    // A reader with no file gets no wake, as libfx's.
    catalog_update.openWake(&state, &reader);
    try std.testing.expect(!state.catalog_wake.isOpen());
    var msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    state.handled_request = &msg;
    defer state.handled_request = null;
    try handleNewSession(&state, arena, &msg);

    var reply_at: ?usize = null;
    var update_at: ?usize = null;
    var lines = std.mem.splitScalar(u8, capture.bytes.items, '\n');
    var index: usize = 0;
    while (lines.next()) |line| : (index += 1) {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, line, .{});
        const object = parsed.value.object;
        if (object.get("id")) |id| if (id == .integer and id.integer == 1) {
            reply_at = index;
            // The reply lists the session's own model only.
            const options = object.get("result").?.object.get("configOptions").?.array.items;
            try std.testing.expectEqualStrings("[{\"value\":\"test/model\",\"name\":\"test/model\"}]", try modelOptionsJson(arena, options));
        };
        const params = object.get("params") orelse continue;
        const update = params.object.get("update") orelse continue;
        const kind = update.object.get("sessionUpdate") orelse continue;
        if (!std.mem.eql(u8, kind.string, "config_option_update")) continue;
        try std.testing.expect(update_at == null);
        update_at = index;
        const options = update.object.get("configOptions").?.array.items;
        try std.testing.expectEqualStrings(
            "[{\"value\":\"test/model\",\"name\":\"test/model\"},{\"value\":\"test/later-model\",\"name\":\"test/later-model\"}]",
            try modelOptionsJson(arena, options),
        );
    }
    // Not lost, and after the reply.
    try std.testing.expect(reply_at != null);
    try std.testing.expect(update_at != null);
    try std.testing.expect(reply_at.? < update_at.?);
}

fn modelOptionsJson(alloc: Allocator, options: []const std.json.Value) ![]const u8 {
    for (options) |option| {
        if (!std.mem.eql(u8, option.object.get("id").?.string, "model")) continue;
        var out: std.Io.Writer.Allocating = .init(alloc);
        try std.json.Stringify.value(option.object.get("options").?, .{}, &out.writer);
        return out.writer.buffered();
    }
    return error.NoModelOption;
}

test "ACP project MCP loading expands workspace environment templates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.mcp.json",
        .data =
        \\{"mcpServers":{"expanded":{"command":"${ACP_MCP_COMMAND}","args":["${ACP_MCP_ARG:-fallback}"],"env":{"TOKEN":"${ACP_MCP_TOKEN}"}}}}
        ,
    });
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();
    try test_home.map.put("ACP_MCP_COMMAND", "node");
    try test_home.map.put("ACP_MCP_TOKEN", "secret-value");
    var approved_names = [_][]u8{@constCast("expanded")};

    var result = try workspace_config.load(
        alloc,
        workspace_path,
        .workspace,
        .{ .approved = &approved_names },
    );
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    const config = result.configs.items[0];
    try std.testing.expectEqualStrings("node", config.command.?);
    try std.testing.expectEqualStrings("fallback", config.args[0]);
    try std.testing.expectEqualStrings("secret-value", config.env[0].value);
}

test "ACP ultrafast new load and resume preserve configured baselines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const env = try AcpSessionTestHome.install(alloc, home_path);
    defer env.deinit();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "ultrafast.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    for ([_]bool{ false, true }) |baseline| {
        for ([_]?bool{ null, false, true }) |process| {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var state = try initAcpSessionTestState(arena, workspace_path, capture);
            defer state.deinit();
            state.cfg.auth_mode = .host_managed;
            state.credential_source = .host_managed;
            state.cfg.minimal_kernel = true;
            state.cfg.allow_acp_mcp = false;
            state.cfg.home_override = home_path;
            state.configured_ultrafast_mode = baseline;
            state.process_ultrafast_override = process;
            state.turn_settings.ultrafast_mode = process orelse baseline;
            state.sessions_v2 = try session_adapter.Store.open(arena, home_path);
            var msg = jsonrpc.Message{
                .id = .{ .integer = 1 },
                .method = "session/new",
                .params_raw = "{\"mcpServers\":[]}",
            };
            try handleNewSession(&state, arena, &msg);
            const active = &state.active_session.?;
            try std.testing.expectEqual(process orelse baseline, active.turn_settings.ultrafast_mode);
            const v2 = active.sink.v2;
            const preferences = try v2.currentPreferences(arena);
            try std.testing.expectEqual(baseline, preferences.ultrafast_mode);
            try v2.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("saved request") },
                .assistant = @constCast("saved answer"),
            } }, types.ConversationLanguage.default());
            const id = try arena.dupe(u8, active.session_id);
            inline for (.{ handleLoadSession, handleResumeSession }) |restore| {
                try server.releaseActiveSession(&state);
                msg.params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{id});
                try restore(&state, arena, &msg);
                const resumed = &state.active_session.?;
                try std.testing.expectEqual(process orelse baseline, resumed.turn_settings.ultrafast_mode);
                const saved = (try resumed.sink.v2.currentPreferences(arena)).ultrafast_mode;
                try std.testing.expectEqual(baseline, saved);
            }
        }
    }
}

test "ACP host-disabled new load and resume skip project MCP effects" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const marker_path = try std.Io.Dir.path.join(
        alloc,
        &.{ workspace_path, "project-mcp-launched" },
    );
    defer alloc.free(marker_path);
    const project_json = try alloc.print(
        "{{\"mcpServers\":{{\"fixture\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf launched > {s}\"]}},\"remote\":{{\"type\":\"http\",\"url\":\"http://127.0.0.1:1/mcp\",\"startup_timeout_ms\":5000}}}}}}",
        .{marker_path},
    );
    defer alloc.free(project_json);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.mcp.json",
        .data = project_json,
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.fx/settings.json",
        .data = "{}",
    });
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-host-disabled.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);
    state.cfg.allow_acp_mcp = false;

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    try std.testing.expect(state.active_session.?.mcp_host == null);
    const session_id = try alloc.dupe(u8, state.active_session.?.session_id);
    defer alloc.free(session_id);

    inline for (.{
        .{ .method = "session/load", .handler = handleLoadSession },
        .{ .method = "session/resume", .handler = handleResumeSession },
    }, 0..) |restore, index| {
        const params = try arena.print(
            "{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}",
            .{session_id},
        );
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 2) },
            .method = restore.method,
            .params_raw = params,
        };
        try restore.handler(&state, arena, &msg);
        try std.testing.expect(state.active_session.?.mcp_host == null);
    }

    const local_request = try arena.print(
        "{{\"name\":\"request-local\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf launched > {s}\"],\"env\":[]}}",
        .{marker_path},
    );
    const remote_request =
        "{\"type\":\"http\",\"name\":\"request-remote\",\"url\":\"http://127.0.0.1:1/mcp\",\"headers\":[]}";
    inline for (.{
        .{ .method = "session/new", .handler = handleNewSession, .server = local_request },
        .{ .method = "session/load", .handler = handleLoadSession, .server = remote_request },
        .{ .method = "session/resume", .handler = handleResumeSession, .server = local_request },
    }, 0..) |request, index| {
        const params = if (std.mem.eql(u8, request.method, "session/new"))
            try arena.print(
                "{{\"mcpServers\":[{s}]}}",
                .{request.server},
            )
        else
            try arena.print(
                "{{\"sessionId\":\"{s}\",\"mcpServers\":[{s}]}}",
                .{ session_id, request.server },
            );
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 10) },
            .method = request.method,
            .params_raw = params,
        };
        try request.handler(&state, arena, &msg);
        try std.testing.expect(state.active_session.?.mcp_host == null);
        try std.testing.expectEqualStrings(
            session_id,
            state.active_session.?.session_id,
        );
    }

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/project-mcp-launched", .{}),
    );
    try capture.sync(io_mod.getIo());
    var captured_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "acp-host-disabled.jsonl",
        .{},
    );
    defer captured_file.close(io_mod.getIo());
    // Each session response lists the model catalog, which grows with the
    // Gateway's, so the whole capture is read rather than a fixed slice.
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 1024 * 1024);
    defer alloc.free(captured);
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, captured, "MCP servers are unavailable in this runtime"),
    );
}

test "ACP new and loaded sessions provide a writable subagent host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-output.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    {
        var state = try initAcpSessionTestState(arena, workspace_path, capture);
        defer state.deinit();
        state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

        var new_msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/new",
            .params_raw = "{\"mcpServers\":[]}",
        };
        try handleNewSession(&state, arena, &new_msg);

        const new_active = &state.active_session.?;
        const new_v2 = new_active.sink.v2;
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            new_active.mode,
        );
        _ = server.applySessionMode(
            state.cfg.mode_registry,
            new_active,
            "review",
        );
        try std.testing.expectEqualStrings("review", new_active.mode);
        try std.testing.expect(state.subagent_host != null);

        try new_v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("remember this") },
            .assistant = @constCast("retained answer"),
        } }, .literal("en"));
        const session_id = try alloc.dupe(u8, new_active.session_id);
        defer alloc.free(session_id);
        try server.releaseActiveSession(&state);
        try std.testing.expect(state.active_session == null);
        try std.testing.expect(state.subagent_host == null);

        var load_params: std.Io.Writer.Allocating = .init(arena);
        defer load_params.deinit();
        try load_params.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &load_params.writer);
        try load_params.writer.writeAll(",\"mcpServers\":[]}");
        var load_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = "session/load",
            .params_raw = load_params.writer.buffered(),
        };
        try handleLoadSession(&state, arena, &load_msg);

        const loaded_active = &state.active_session.?;
        try std.testing.expect(loaded_active.sink == .v2);
        try std.testing.expectEqual(@as(usize, 1), loaded_active.session_rt.historyLen());
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            loaded_active.mode,
        );
        try std.testing.expect(state.subagent_host != null);

        try capture.sync(io_mod.getIo());
    }
    var captured_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "acp-output.jsonl",
        .{},
    );
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(
        alloc,
        &captured_file,
        64 * 1024,
    );
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "\"id\":1") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"id\":2") != null);
}

test "a switch away from a session drops the reports its host queued and closes its host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-output.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const subagents = state.subagent_host.?;
    // A report and a message the host posted that no prompt took.
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    try subagents.report_sink.?.post(subagents, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "child-1", .text = "found it" } });
    try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 2), state.report_calls.items.len);

    server.stopSubagentsForSwitch(&state);
    try std.testing.expect(state.subagent_host == null);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), state.report_calls.items.len);
    // The session stays until the switch releases it.
    try std.testing.expect(state.active_session != null);
    // With no session to leave, a second call has nothing to do.
    try server.releaseActiveSession(&state);
    server.stopSubagentsForSwitch(&state);
    try std.testing.expect(state.active_session == null);
}

/// One `session/list` answer read back from the test's capture file: its session ids in order, and its nextCursor.
const ListedPage = struct {
    ids: []const []const u8,
    next_cursor: ?[]const u8,
};

fn listOnePage(
    state: *server.ServerState,
    arena: Allocator,
    capture: *std.Io.File,
    request_id: i64,
    cursor: ?[]const u8,
) !ListedPage {
    var params_raw: ?[]const u8 = null;
    if (cursor) |value| {
        var params_out: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeJsonCompact(.{ .cursor = value }, &params_out.writer);
        params_raw = params_out.written();
    }
    var msg = jsonrpc.Message{ .id = .{ .integer = request_id }, .method = "session/list", .params_raw = params_raw };
    try handleListSessions(state, arena, &msg);

    const captured = try readCaptured(capture, arena);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var last_line: []const u8 = "";
    while (lines.next()) |raw| {
        const text = std.mem.trim(u8, raw, " \r\t");
        if (text.len > 0) last_line = text;
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, last_line, .{});
    const result = parsed.object.get("result") orelse return error.TestUnexpectedResult;
    const sessions = result.object.get("sessions") orelse return error.TestUnexpectedResult;
    var ids: std.ArrayList([]const u8) = .empty;
    for (sessions.array.items) |item| {
        const id = (item.object.get("sessionId") orelse return error.TestUnexpectedResult).string;
        try ids.append(arena, id);
    }
    const next_cursor = if (result.object.get("nextCursor")) |value| value.string else null;
    return .{ .ids = ids.items, .next_cursor = next_cursor };
}

test "a paged session/list reads v1's sessions once for the whole listing" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const profile_paths = @import("../core/shared/profile_paths.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io, "acp-output.jsonl", .{ .read = true });
    defer capture.close(io);
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    // 101 v2 root sessions: one more than a page holds, so the listing takes two pages.
    const v2_session_count: u64 = 101;
    var id_buf: [32]u8 = undefined;
    var i: u64 = 0;
    while (i < v2_session_count) : (i += 1) {
        const id = try std.mem.print(&id_buf, "list-{d:0>3}", .{i});
        const s = try state.sessions_v2.?.manager.openImport(.{ .id = id, .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, .turn_committed }, 5000 + i);
        try s.publishImport();
    }

    // One v1 root session, copied as v1 left it: its folder and its three files, private.
    const v1_id = "cb1PK0RGxCmY";
    const fixture_dir_path = try std.Io.Dir.path.join(arena, &.{ @import("test_paths").source_root, "..", "tests", "fixtures", "v1-sessions", "plain", "sessions", v1_id });
    var fixture_dir = try std.Io.Dir.cwd().openDir(io, fixture_dir_path, .{});
    defer fixture_dir.close(io);
    var home_dir = try tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, profile_paths.root_dir_name);
    defer fx_dir.close();
    var sessions_dir = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.sessions_dir_name);
    defer sessions_dir.close();
    var v1_dir = try io_mod.openOrCreateVerifiedPrivateDir(&sessions_dir, v1_id);
    defer v1_dir.close();
    for ([_][]const u8{ "session.json", "events.jsonl", "permissions.json" }) |name| {
        const bytes = try fixture_dir.readFileAlloc(io, name, arena, .limited(1 << 24));
        try v1_dir.dir.writeFile(io, .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    }

    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "core,acp");
    defer debug_trace.resetForTest();

    // Page through the listing as a client does, following each nextCursor.
    const max_list_pages: usize = 10;
    const expected_total_ids: usize = 102;
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var total_ids: usize = 0;
    var v1_hits: usize = 0;
    var pages: usize = 0;
    var next_id: i64 = 10;
    var cursor: ?[]const u8 = null;
    var listed_ids: std.ArrayList([]const u8) = .empty;
    while (pages < max_list_pages) {
        pages += 1;
        const page = try listOnePage(&state, arena, &capture, next_id, cursor);
        next_id += 1;
        for (page.ids) |id| {
            total_ids += 1;
            if (std.mem.eql(u8, id, v1_id)) v1_hits += 1;
            try seen.put(id, {});
            try listed_ids.append(arena, id);
        }
        cursor = page.next_cursor;
        if (cursor == null) break;
    }
    try std.testing.expect(cursor == null);

    try std.testing.expectEqual(@as(usize, 2), pages);
    try std.testing.expectEqual(expected_total_ids, total_ids);
    try std.testing.expectEqual(total_ids, seen.count());
    try std.testing.expectEqual(@as(usize, 1), v1_hits);

    // An abandoned listing: page 1 with no cursor, never followed. It keeps its roots until the restart drops them.
    const abandoned = try listOnePage(&state, arena, &capture, next_id, null);
    next_id += 1;
    try std.testing.expect(abandoned.ids.len <= listed_ids.items.len);
    for (abandoned.ids, 0..) |id, index| try std.testing.expectEqualStrings(listed_ids.items[index], id);

    // A restart: page 1 with no cursor, page 2 from its cursor (the listing ends), then page 2 again.
    const restart_first = try listOnePage(&state, arena, &capture, next_id, null);
    next_id += 1;
    const restart_cursor = restart_first.next_cursor orelse return error.TestUnexpectedResult;
    const restart_second = try listOnePage(&state, arena, &capture, next_id, restart_cursor);
    next_id += 1;
    try std.testing.expect(restart_second.next_cursor == null);
    const repeated = try listOnePage(&state, arena, &capture, next_id, restart_cursor);

    try std.testing.expectEqual(listed_ids.items.len, restart_first.ids.len + restart_second.ids.len);
    for (restart_first.ids, 0..) |id, index| try std.testing.expectEqualStrings(listed_ids.items[index], id);
    for (restart_second.ids, 0..) |id, index| {
        try std.testing.expectEqualStrings(listed_ids.items[restart_first.ids.len + index], id);
    }
    try std.testing.expectEqual(restart_second.ids.len, repeated.ids.len);
    for (repeated.ids, 0..) |id, index| try std.testing.expectEqualStrings(restart_second.ids[index], id);

    // Closing the trace flushes it to disk before it is read.
    debug_trace.resetForTest();
    const trace = try tmp.dir.readFileAlloc(io, "trace.log", arena, .limited(1 << 20));
    var catalog_reads: usize = 0;
    var v1_roots_reused: usize = 0;
    var v1_roots_read: usize = 0;
    var v1_roots_dropped: usize = 0;
    var dropped_by_new_listing: usize = 0;
    var trace_lines = std.mem.splitScalar(u8, trace, '\n');
    while (trace_lines.next()) |trace_line| {
        if (std.mem.find(u8, trace_line, "session catalog cache reused=") != null) catalog_reads += 1;
        if (std.mem.find(u8, trace_line, "session operation=list v1_roots=reused") != null) v1_roots_reused += 1;
        if (std.mem.find(u8, trace_line, "session operation=list v1_roots=read") != null) v1_roots_read += 1;
        if (std.mem.find(u8, trace_line, "session operation=list v1_roots=dropped") != null) v1_roots_dropped += 1;
        if (std.mem.find(u8, trace_line, "v1_roots=dropped reason=new_listing") != null) dropped_by_new_listing += 1;
    }
    // Four reads: the first listing, the abandoned page 1, the restart's page 1, and the repeated cursor.
    // Two reuses: page 2 of the first listing and page 2 of the restart. The restart drops the abandoned
    // listing's roots, as a new listing. The repeated cursor reads again, since the restart's listing has ended.
    try std.testing.expectEqual(@as(usize, 4), catalog_reads);
    try std.testing.expectEqual(@as(usize, 2), v1_roots_reused);
    try std.testing.expectEqual(@as(usize, 4), v1_roots_read);
    try std.testing.expectEqual(@as(usize, 1), v1_roots_dropped);
    try std.testing.expectEqual(@as(usize, 1), dropped_by_new_listing);
}

test "a session list leaves updatedAt out for a time past 9999 and keeps a normal one" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io, "acp-output.jsonl", .{ .read = true });
    defer capture.close(io);
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    const normal = try state.sessions_v2.?.manager.openImport(.{ .id = "list-normal", .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
    defer normal.release();
    // A session's time is its newest message (D110).
    _ = try normal.appendAt(&.{ .turn_started, .{ .item = .{ .type = "user", .data = "{\"text\":\"list\"}" } }, .turn_committed }, 5000);
    try normal.publishImport();

    const late = try state.sessions_v2.?.manager.openImport(.{ .id = "list-late", .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
    defer late.release();
    _ = try late.appendAt(&.{ .turn_started, .{ .item = .{ .type = "user", .data = "{\"text\":\"list\"}" } }, .turn_committed }, @as(u64, std.math.maxInt(i64)));
    try late.publishImport();

    var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/list", .params_raw = null };
    try handleListSessions(&state, arena, &msg);

    const captured = try readCaptured(&capture, arena);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var last_line: []const u8 = "";
    while (lines.next()) |raw| {
        const text = std.mem.trim(u8, raw, " \r\t");
        if (text.len > 0) last_line = text;
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, last_line, .{});
    const result = parsed.object.get("result") orelse return error.TestUnexpectedResult;
    const listed = result.object.get("sessions") orelse return error.TestUnexpectedResult;
    var late_seen = false;
    var normal_seen = false;
    for (listed.array.items) |item| {
        const id = (item.object.get("sessionId") orelse return error.TestUnexpectedResult).string;
        const updated_at = item.object.get("updatedAt");
        if (std.mem.eql(u8, id, "list-late")) {
            late_seen = true;
            try std.testing.expect(updated_at == null);
        } else if (std.mem.eql(u8, id, "list-normal")) {
            normal_seen = true;
            try std.testing.expectEqualStrings("1970-01-01T00:00:05Z", (updated_at orelse return error.TestUnexpectedResult).string);
        }
    }
    try std.testing.expect(late_seen and normal_seen);
}

test "a reload under another cwd and a libfx/new drop what the host they replace queued" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-output.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const subagents = state.subagent_host.?;
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    // A child's message sits between two reports, and no log of the parent holds it.
    try subagents.report_sink.?.post(subagents, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "child-1", .text = "a note for you" } });
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-3", .work_id = "work-3", .call_id = "call-3", .outcome = .completed, .output = "done" } });
    try std.testing.expectEqual(@as(usize, 3), state.worker.queuedPromptCount());

    // A reload under another cwd: the host is joined and the reports the log owes are dropped, which it posts again.
    // The message stays queued for the reopened session, with its call, and the session stays until it is released.
    server.stopSubagentsForReopen(&state);
    try std.testing.expect(state.subagent_host == null);
    try std.testing.expectEqual(@as(usize, 1), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 1), state.report_calls.items.len);
    try std.testing.expect(state.report_calls.items[0].outcome == null);
    try std.testing.expectEqualStrings("child-1", state.report_calls.items[0].child_id);
    try std.testing.expect(state.active_session != null);
    // With no session to reload, a second call has nothing to do.
    try server.releaseActiveSession(&state);
    server.stopSubagentsForReopen(&state);

    // A libfx/new session replaces a session whose host queued a report, and drops all the mail, a message too.
    try handleNewSession(&state, arena, &new_msg);
    const next = state.subagent_host.?;
    try next.report_sink.?.post(next, .{ .report = .{ .agent = "reviewer", .child_id = "child-2", .work_id = "work-2", .call_id = "call-2", .outcome = .completed, .output = "done" } });
    try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
    var libfx_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "libfx/new",
        .params_raw = "{}",
    };
    try handleNewLibfxSession(&state, arena, &libfx_msg);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), state.report_calls.items.len);
    try std.testing.expect(state.subagent_host == null);
}

test "libfx/new uses a valid host session id and generates one when none is named" {
    const alloc = std.testing.allocator;
    const id = (try requestedLibfxSessionId(alloc, "{\"sessionId\":\"wrun_01M3X0485FF9GX5ZA6FWMGR503\"}")).?;
    defer alloc.free(id);
    try std.testing.expectEqualStrings("wrun_01M3X0485FF9GX5ZA6FWMGR503", id);
    try std.testing.expect((try requestedLibfxSessionId(alloc, null)) == null);
    try std.testing.expect((try requestedLibfxSessionId(alloc, "{}")) == null);
    try std.testing.expect((try requestedLibfxSessionId(alloc, "{\"sessionId\":null}")) == null);
}

test "libfx/new rejects a session id that is not header and path safe" {
    const alloc = std.testing.allocator;
    const bad = [_][]const u8{
        "{\"sessionId\":\"\"}",
        "{\"sessionId\":\"..\"}",
        "{\"sessionId\":\"a/b\"}",
        "{\"sessionId\":\"a b\"}",
        "{\"sessionId\":\"a\\r\\nx-injected: 1\"}",
        "{\"sessionId\":42}",
        "[]",
        "{",
    };
    for (bad) |params| {
        try std.testing.expectError(error.InvalidSessionId, requestedLibfxSessionId(alloc, params));
    }
    const long = "{\"sessionId\":\"" ++ text_utils.repeat("a", 256) ++ "\"}";
    try std.testing.expectError(error.InvalidSessionId, requestedLibfxSessionId(alloc, long));
}

test "a load of the active journaled libfx session replays the history its journal folded in" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-new.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.cfg.allow_acp_mcp = false;

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "libfx/new",
        .params_raw = "{\"sessionId\":\"journal-reload\"}",
    };
    try handleNewLibfxSession(&state, arena, &new_msg);
    const active = &state.active_session.?;
    try active.sink.openJournalForTest(arena, active.session_id, prompt_handler.journalWire(&state), false);
    try active.session_rt.appendAssistantHistoryTurn(arena, "journaled question", "journaled answer");

    var load_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-load.jsonl", .{ .read = true });
    defer load_capture.close(io_mod.getIo());
    state.writer = .{ .stdout = load_capture };
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"journal-reload\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&state, arena, &load_msg);
    try load_capture.sync(io_mod.getIo());

    var read_load = try tmp.dir.openFile(io_mod.getIo(), "acp-load.jsonl", .{});
    defer read_load.close(io_mod.getIo());
    const load_out = try io_mod.readFileToEnd(alloc, &read_load, 64 * 1024);
    defer alloc.free(load_out);
    try std.testing.expect(std.mem.find(u8, load_out, "\"error\"") == null);
    try std.testing.expect(std.mem.find(u8, load_out, "journaled question") != null);
    try std.testing.expect(std.mem.find(u8, load_out, "journaled answer") != null);
}

test "eb03: formatPendingInputsNotice formats singular and plural notices with prompt texts" {
    const alloc = std.testing.allocator;
    const single = try formatPendingInputsNotice(alloc, &.{"first steer"});
    defer alloc.free(single);
    try std.testing.expectEqualStrings(
        "1 prompt you sent before fx stopped was not delivered:\n\nfirst steer",
        single,
    );

    const multiple = try formatPendingInputsNotice(alloc, &.{ "first steer", "second steer" });
    defer alloc.free(multiple);
    try std.testing.expectEqualStrings(
        "2 prompts you sent before fx stopped were not delivered:\n\nfirst steer\n\nsecond steer",
        multiple,
    );
}

// The replay sends the notice as an agent message, which loses its escapes
// as the live one does; the prompts lose
// theirs first, so a link one of them opens never takes fx's line breaks or
// the prompt after it.
test "the not-delivered notice keeps each prompt's escapes to that prompt" {
    const alloc = std.testing.allocator;
    const notice = try formatPendingInputsNotice(alloc, &.{ "\x1b]8;;https://a.example\x1b\\first", "second \x1b[31m" });
    defer alloc.free(notice);
    const shown = try prompt_handler.stripAnsiAlloc(alloc, notice);
    defer if (shown.ptr != notice.ptr) alloc.free(shown);
    try std.testing.expectEqualStrings(
        "2 prompts you sent before fx stopped were not delivered:\n\n[first](https://a.example)\n\nsecond ",
        shown,
    );
}

test "a replayed tool result loses its escapes, a failure's and a shell's too" {
    const alloc = std.testing.allocator;
    var identities: tool_call_identities.Record = .{};
    defer identities.deinit(alloc);
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    const replay_sources: ReplaySources = .{ .alloc = alloc, .workspace_root = "/tmp/workspace", .sources = &sources };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { name: []const u8, status: types.PersistedToolStatus, output: []const u8, shown: []const u8 };
    for ([_]Case{
        .{ .name = "glob_files", .status = .success, .output = "\x1b[31mred\x1b[0m \x1b]8;;https://a.example\x07docs\x1b]8;;\x07", .shown = "red [docs](https://a.example)" },
        .{ .name = "glob_files", .status = .failure, .output = "\x1b[1mfailed\x1b[0m", .shown = "failed" },
        .{ .name = "shell", .status = .success, .output = "{\"state\":\"completed\",\"output_delta\":\"\\u001b[32mok\\u001b[0m\\n\"}", .shown = "ok\n" },
    }) |case| {
        errdefer std.debug.print("{s} {t}\n", .{ case.name, case.status });
        const call: types.ToolCall = .{ .id = "call_1", .name = case.name, .arguments_json = "{}" };
        const result: types.PersistedToolResult = .{
            .tool_call_id = try arena.dupe(u8, "call_1"),
            .tool_name = try arena.dupe(u8, case.name),
            .status = case.status,
            .output = try arena.dupe(u8, case.output),
            .output_bytes = case.output.len,
            .stored_output_bytes = case.output.len,
        };
        const frame = try planToolCallFrame(arena, builtin_tools.registry, null, &identities, replay_sources, call, result);
        try std.testing.expectEqualStrings(case.shown, frame.content_text.?);
    }
}

test "eb03: ACP session/load and session/resume report pending accepted inputs once without altering history" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    inline for (.{ handleLoadSession, handleResumeSession }) |restore| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home_path);
        const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace_path);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-pending.jsonl", .{ .read = true });
        defer capture.close(io_mod.getIo());
        var state = try initAcpSessionTestState(arena, workspace_path, capture);
        defer state.deinit();
        state.cfg.auth_mode = .host_managed;
        state.credential_source = .host_managed;
        state.cfg.allow_acp_mcp = false;
        state.cfg.home_override = home_path;
        state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

        var new_msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/new",
            .params_raw = "{\"mcpServers\":[]}",
        };
        try handleNewSession(&state, arena, &new_msg);
        const v2 = state.active_session.?.sink.v2;
        try v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("initial turn") },
            .assistant = @constCast("initial reply"),
        } }, types.ConversationLanguage.default());
        _ = try v2.recordInputAccepted("undelivered steer one");
        _ = try v2.recordInputAccepted("undelivered steer two");
        const sid = try arena.dupe(u8, state.active_session.?.session_id);
        try server.releaseActiveSession(&state);

        // Truncate the capture file before the first restore so we inspect only restore output.
        var restore_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-restore.jsonl", .{ .read = true });
        defer restore_capture.close(io_mod.getIo());
        state.writer = .{ .stdout = restore_capture };

        var restore_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = if (restore == handleLoadSession) "session/load" else "session/resume",
            .params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{sid}),
        };
        try restore(&state, arena, &restore_msg);
        try restore_capture.sync(io_mod.getIo());

        var read_first = try tmp.dir.openFile(io_mod.getIo(), "acp-restore.jsonl", .{});
        defer read_first.close(io_mod.getIo());
        const first_out = try io_mod.readFileToEnd(alloc, &read_first, 64 * 1024);
        defer alloc.free(first_out);
        try std.testing.expect(std.mem.find(u8, first_out, "2 prompts you sent before fx stopped were not delivered:") != null);
        try std.testing.expect(std.mem.find(u8, first_out, "undelivered steer one") != null);
        try std.testing.expect(std.mem.find(u8, first_out, "undelivered steer two") != null);
        try std.testing.expectEqual(@as(usize, 1), state.active_session.?.session_rt.agent.history.items.len);

        // A second restore does not report them again.
        try server.releaseActiveSession(&state);
        var second_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-restore-2.jsonl", .{ .read = true });
        defer second_capture.close(io_mod.getIo());
        state.writer = .{ .stdout = second_capture };
        try restore(&state, arena, &restore_msg);
        try second_capture.sync(io_mod.getIo());
        var read_second = try tmp.dir.openFile(io_mod.getIo(), "acp-restore-2.jsonl", .{});
        defer read_second.close(io_mod.getIo());
        const second_out = try io_mod.readFileToEnd(alloc, &read_second, 64 * 1024);
        defer alloc.free(second_out);
        try std.testing.expect(std.mem.find(u8, second_out, "were not delivered:") == null);
    }
}

test "eb03: failed ACP restore notice still withdraws accepted inputs" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_path);

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-init.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home_path;
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = state.active_session.?.sink.v2;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("withdraw despite acp notice error");
    const sid = try arena.dupe(u8, state.active_session.?.session_id);
    try server.releaseActiveSession(&state);

    const FailingWriter = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {
            return error.BrokenPipe;
        }
    };
    var sink: u8 = 0;
    state.writer = jsonrpc.Writer.initCallback(&sink, FailingWriter.write);
    const reopened = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);
    state.active_session = .{
        .session_id = try alloc.dupe(u8, sid),
        .sink = .{ .v2 = reopened },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    defer {
        state.active_session.?.session_rt.deinit(alloc);
        alloc.free(state.active_session.?.session_id);
        alloc.free(state.active_session.?.model);
        state.active_session.?.sink.close();
        state.active_session = null;
    }

    try notifyPendingAcceptedInputs(&state, alloc, sid);
    var remaining = try reopened.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);

    // Reloading on the same open handle sees the withdrawal at seq > opened_last_seq.
    var second_calls: usize = 0;
    const CountWriter = struct {
        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    };
    state.writer = jsonrpc.Writer.initCallback(&second_calls, CountWriter.write);
    try notifyPendingAcceptedInputs(&state, alloc, sid);
    try std.testing.expectEqual(@as(usize, 0), second_calls);
}

test "eb03: notifyPendingAcceptedInputs scans without holding session_write_mutex" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_path);

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-init-lock.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home_path;
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = state.active_session.?.sink.v2;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("lock-free acp scan");
    const sid = try arena.dupe(u8, state.active_session.?.session_id);
    try server.releaseActiveSession(&state);

    const reopened = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);

    const SyncWriter = struct {
        mutex: *std.Io.Mutex,
        locked_ready: std.Io.Event = .unset,
        scan_done: std.Io.Event = .unset,
        saw_locked_during_scan: std.atomic.Value(bool) = .init(false),
        frames: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.mutex.tryLock()) {
                self.mutex.unlock(io_mod.getIo());
            } else {
                self.saw_locked_during_scan.store(true, .release);
            }
            try self.frames.appendSlice(std.testing.allocator, line);
            self.scan_done.set(io_mod.getIo());
        }

        fn holdLock(self: *@This()) void {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.locked_ready.set(io_mod.getIo());
            self.scan_done.waitUncancelable(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
    };

    state.active_session = .{
        .session_id = try alloc.dupe(u8, sid),
        .sink = .{ .v2 = reopened },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    defer {
        state.active_session.?.session_rt.deinit(alloc);
        alloc.free(state.active_session.?.session_id);
        alloc.free(state.active_session.?.model);
        state.active_session.?.sink.close();
        state.active_session = null;
    }

    var ctx = SyncWriter{ .mutex = &state.active_session.?.session_write_mutex };
    defer ctx.frames.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&ctx, SyncWriter.write);

    const holder = try std.Thread.spawn(.{}, SyncWriter.holdLock, .{&ctx});
    ctx.locked_ready.waitUncancelable(io_mod.getIo());
    try notifyPendingAcceptedInputs(&state, alloc, sid);
    holder.join();

    try std.testing.expect(ctx.saw_locked_during_scan.load(.acquire));
    try std.testing.expect(std.mem.find(u8, ctx.frames.items, "lock-free acp scan") != null);
    var remaining = try reopened.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
}

test "eb03: failed ACP pending input scan sends error chunk and leaves records pending" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_path);

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-init-err.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, capture);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home_path;
    state.sessions_v2 = try session_adapter.Store.open(arena, home_path);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = state.active_session.?.sink.v2;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("keep across failed acp scan");
    const sid = try arena.dupe(u8, state.active_session.?.session_id);
    try server.releaseActiveSession(&state);

    var notice_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-err-notice.jsonl", .{ .read = true });
    defer notice_capture.close(io_mod.getIo());
    state.writer = .{ .stdout = notice_capture };

    const reopened = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);
    state.active_session = .{
        .session_id = try alloc.dupe(u8, sid),
        .sink = .{ .v2 = reopened },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    defer if (state.active_session != null) {
        state.active_session.?.session_rt.deinit(alloc);
        alloc.free(state.active_session.?.session_id);
        alloc.free(state.active_session.?.model);
        state.active_session.?.sink.close();
        state.active_session = null;
    };

    const log_rel = try std.Io.Dir.path.join(alloc, &.{ "home", ".fx", "sessions", "v2", sid, "log.jsonl" });
    defer alloc.free(log_rel);
    const saved_log = try tmp.dir.readFileAlloc(io_mod.getIo(), log_rel, alloc, .limited(1 << 20));
    defer alloc.free(saved_log);
    {
        var f = try tmp.dir.openFile(io_mod.getIo(), log_rel, .{ .mode = .read_write });
        defer f.close(io_mod.getIo());
        // The open input's own line: the restore reads only the lines of the
        // inputs still open, so a damaged line elsewhere doesn't stop it.
        const at = std.mem.find(u8, saved_log, "keep across failed acp scan").?;
        const line_start = if (std.mem.findScalarLast(u8, saved_log[0..at], '\n')) |end| end + 1 else 0;
        try f.writePositionalAll(io_mod.getIo(), "not valid json\n", line_start);
    }

    try notifyPendingAcceptedInputs(&state, alloc, sid);
    try notice_capture.sync(io_mod.getIo());
    var read_out = try tmp.dir.openFile(io_mod.getIo(), "acp-err-notice.jsonl", .{});
    defer read_out.close(io_mod.getIo());
    const out = try io_mod.readFileToEnd(alloc, &read_out, 64 * 1024);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "Couldn't restore prompts sent before fx stopped: corrupt.") != null);

    // Close active_session, restore log.jsonl, and verify the accepted record is still pending.
    state.active_session.?.session_rt.deinit(alloc);
    alloc.free(state.active_session.?.session_id);
    alloc.free(state.active_session.?.model);
    state.active_session.?.sink.close();
    state.active_session = null;

    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = log_rel, .data = saved_log });
    const retry = try session_adapter.Session.resumeSession(alloc, &state.sessions_v2.?, .{ .id = sid }, workspace_path, .acp);
    defer retry.close();
    var remaining = try retry.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), remaining.ids.len);
    try std.testing.expectEqualStrings("keep across failed acp scan", remaining.texts[0]);
}

test "ACP profileMcpServers loads mod MCP servers and clash notes through shared helper" {
    if (comptime build_options.libfx) return;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    try tmp.dir.createDirPath(io, "src-beta");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);
    const beta_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-beta");
    defer alloc.free(beta_src);

    try tmp.dir.writeFile(io, .{
        .sub_path = "src-alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"mod_srv\":{\"command\":\"bin/srv\"},\"clash\":{\"command\":\"bin/c1\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-beta/mod.json",
        .data = "{\"name\":\"beta\",\"version\":\"1.0.0\",\"mcp\":{\"clash\":{\"command\":\"bin/c2\"}}}",
    });

    const mods_mod = @import("../core/mods/mods.zig");
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "beta", beta_src));

    var state: server.ServerState = .{
        .alloc = alloc,
        .cfg = .{
            .default_model = "m",
            .default_agent_step_limit = 1,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .gateway_provider = test_builtin_gateway.provider,
            .provider_set = provider_set.gateway_only(acp_session_test_bundle),
            .secret_store = host.unavailable_secret_store,
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_bytes = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 1024,
            .max_history_turns = 10,
            .context_registry = undefined,
            .mode_registry = undefined,
            .home_override = home,
        },
        .writer = undefined,
    };

    var configs: mcp_servers.OwnedServerConfigs = .{};
    defer configs.deinit(alloc);
    try appendMcpConfigs(&state, alloc, "{\"_meta\":{\"fx\":{\"profileMcpServers\":true}}}", workspace, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.items.len);
    try std.testing.expectEqualStrings("mod_srv", configs.items.items[0].name);
    try std.testing.expectEqual(mcp_contract.ConfigSource.mod, configs.items.items[0].source);
    try std.testing.expectEqualStrings("alpha", configs.items.items[0].mod_name.?);
    try std.testing.expect(configs.mod_pins != null);
    try std.testing.expectEqual(@as(usize, 1), configs.notes.len);
    try std.testing.expect(std.mem.find(u8, configs.notes[0], "alpha, beta") != null);
}

test "ACP writeAvailableCommandsArray advertises native commands only outside minimal kernel" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var state: server.ServerState = .{
        .alloc = std.testing.allocator,
        .cfg = .{
            .default_model = "m",
            .default_agent_step_limit = 1,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .gateway_provider = test_builtin_gateway.provider,
            .provider_set = provider_set.gateway_only(acp_session_test_bundle),
            .secret_store = host.unavailable_secret_store,
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_bytes = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 1024,
            .max_history_turns = 10,
            .context_registry = undefined,
            .mode_registry = undefined,
        },
        .writer = undefined,
    };
    var native_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer native_out.deinit();
    try writeAvailableCommandsArray(&native_out.writer, &state);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"compact\",\"description\":\"Summarize context into a fresh window\"},{\"name\":\"rename\",\"description\":\"Rename the session, or name it again from recent messages\"}]",
        native_out.writer.buffered(),
    );

    state.cfg.minimal_kernel = true;
    var minimal_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer minimal_out.deinit();
    try writeAvailableCommandsArray(&minimal_out.writer, &state);
    try std.testing.expectEqualStrings("[]", minimal_out.writer.buffered());
}

test "an MCP identity lookup that runs out of memory fails the session replay" {
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = fixture.server }};
    var runtime: mcp_runtime.Runtime = undefined;
    try runtime.start(std.testing.allocator, std.testing.io, &configs, &fixture.inherited, fixture.options());
    defer runtime.deinit();
    var mcp: mcp_host.Host = undefined;
    try mcp.catalog.init(std.testing.allocator, std.testing.io, &runtime, .{});
    defer mcp.catalog.deinit();
    try std.testing.expect(mcp.catalog.hasTool("mcp_fake_echo", .unrestricted, null));
    {
        var check = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer check.deinit();
        try std.testing.expect((try mcp.catalog.toolIdentity(check.allocator(), "mcp_fake_echo")) != null);
    }

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(std.testing.allocator);
    const replay_sources: ReplaySources = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
    };
    const call: types.ToolCall = .{ .id = "call_1", .name = "mcp_fake_echo", .arguments_json = "{}" };
    var recorded_server = "recorded_server".*;
    var recorded_tool = "recorded_tool".*;
    var recorded_title = "Recorded title".*;
    var identities: tool_call_identities.Record = .{};
    defer identities.deinit(std.testing.allocator);
    try identities.remember(std.testing.allocator, .none, "mcp_fake_echo", .{
        .server = recorded_server[0..],
        .tool = recorded_tool[0..],
        .title = recorded_title[0..],
    });

    // Each allocation in turn fails, once. An out-of-memory error that the
    // replay swallows shows up as a success after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        if (planToolCallFrame(once.allocator(), builtin_tools.registry, &mcp, &identities, replay_sources, call, null)) |_| {
            if (once.induced) {
                const swallowed: anyerror = error.SwallowedOutOfMemory;
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), swallowed);
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // Without a live catalog the replay reads the recorded
    // identity, and its out-of-memory errors fail the replay too.
    fail_index = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        if (planToolCallFrame(once.allocator(), builtin_tools.registry, null, &identities, replay_sources, call, null)) |_| {
            if (once.induced) {
                const swallowed: anyerror = error.SwallowedOutOfMemory;
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), swallowed);
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "session replay uses the live MCP identity over the recorded one, and the recorded one without a live catalog" {
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = fixture.server }};
    var runtime: mcp_runtime.Runtime = undefined;
    try runtime.start(std.testing.allocator, std.testing.io, &configs, &fixture.inherited, fixture.options());
    defer runtime.deinit();
    var mcp: mcp_host.Host = undefined;
    try mcp.catalog.init(std.testing.allocator, std.testing.io, &runtime, .{});
    defer mcp.catalog.deinit();
    try std.testing.expect(mcp.catalog.hasTool("mcp_fake_echo", .unrestricted, null));

    var recorded_server = "recorded_server".*;
    var recorded_tool = "recorded_tool".*;
    var recorded_title = "Recorded title".*;
    var identities: tool_call_identities.Record = .{};
    defer identities.deinit(std.testing.allocator);
    try identities.remember(std.testing.allocator, .none, "mcp_fake_echo", .{
        .server = recorded_server[0..],
        .tool = recorded_tool[0..],
        .title = recorded_title[0..],
    });

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(std.testing.allocator);
    const replay_sources: ReplaySources = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
    };
    const call: types.ToolCall = .{ .id = "call_1", .name = "mcp_fake_echo", .arguments_json = "{}" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const live = try planToolCallFrame(arena_state.allocator(), builtin_tools.registry, &mcp, &identities, replay_sources, call, null);
    try std.testing.expectEqualStrings("echo", live.title);
    try std.testing.expectEqualStrings("fake", live.meta.mcp.?.server);

    const recorded = try planToolCallFrame(arena_state.allocator(), builtin_tools.registry, null, &identities, replay_sources, call, null);
    try std.testing.expectEqualStrings("Recorded title", recorded.title);
}

test "ACP history replay uses display_output when present and falls back to output" {
    const new_output = "Path not found: nowhere&quot;dir";
    const old_output = "Path not found: old&quot;dir";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "tst2245-replay.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, capture);
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_new", .name = "read_file", .arguments_json = "{\"path\":\"nowhere\\\"dir\"}" },
        .{ .id = "call_old", .name = "read_file", .arguments_json = "{\"path\":\"old\\\"dir\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_new"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(new_output),
            .display_output = @constCast("Path not found: nowhere\"dir"),
            .output_bytes = new_output.len,
            .stored_output_bytes = new_output.len,
        },
        .{
            .tool_call_id = @constCast("call_old"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(old_output),
            .output_bytes = old_output.len,
            .stored_output_bytes = old_output.len,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    try sendTestHistoryTurn(&state, arena, "session-tst2245", .{ .assistant = .{
        .user = .{ .text = @constCast("replay failures") },
        .assistant = @constCast("Done."),
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);

    try std.testing.expect(std.mem.find(u8, captured, "Path not found: nowhere\\\"dir") != null);
    try std.testing.expect(std.mem.find(u8, captured, "nowhere&quot;dir") == null);
    try std.testing.expect(std.mem.find(u8, captured, "Path not found: old&quot;dir") != null);
}

test "traceAcpWorkspaceDiagnostics emits lines only when mcp scope is enabled" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    const diagnostics = [_]project_config.WorkspaceDiagnostic{.{
        .cause = .missing_environment_variable,
        .server_name = @constCast("diag-srv"),
        .environment_field = .argument,
        .environment_variable = @constCast("MISSING_VAR"),
    }};

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    traceAcpWorkspaceDiagnostics(&diagnostics);

    try debug_trace.configureForTestWithScopes(alloc, trace_path, "paint");
    traceAcpWorkspaceDiagnostics(&diagnostics);
    debug_trace.shutdown();
    const filtered_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(filtered_trace);
    try std.testing.expectEqualStrings("", filtered_trace);

    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp");
    traceAcpWorkspaceDiagnostics(&diagnostics);
    debug_trace.shutdown();
    const enabled_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(enabled_trace);
    try std.testing.expect(std.mem.find(u8, enabled_trace, "[mcp] ACP workspace MCP config skipped cause=missing_environment_variable server=diag-srv field=argument variable=MISSING_VAR") != null);
}
