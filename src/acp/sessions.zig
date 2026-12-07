const std = @import("std");
const image_snapshots = @import("../builtins/image_snapshots.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("shared").io;
const local_time = @import("shared").local_time;
const debug_trace = @import("shared").debug_trace;
const agent_frame = @import("shared").agent_frame;
const recovery_prompt = @import("shared").recovery_prompt;
const turn_continuation = @import("../libfx/continuation/continuation.zig");
const mem_utils = @import("shared").mem_utils;
const text_utils = @import("shared").text_utils;
const jsonrpc = @import("../protocol/jsonrpc.zig");
const frame_writer = @import("../protocol/libfx/writer.zig");
const libfx_hooks = @import("../protocol/libfx/libfx_hooks.zig");
const sh_fx = @import("../protocol/fx/sh_fx.zig");
const acp_types = @import("../protocol/acp/types.zig");
const fx_messages = @import("../protocol/libfx/fx_messages.zig");
const session_info = @import("../protocol/libfx/session_info.zig");
const session_join = @import("session_join.zig");
const sessionInfoParams = session_info.sessionInfoParams;
const usageUpdateParams = session_info.usageUpdateParams;
const writeModelConfigOption = session_info.writeModelConfigOption;
const writeProviderConfigOption = session_info.writeProviderConfigOption;
const writeModeConfigOption = session_info.writeModeConfigOption;
const writeModesArray = session_info.writeModesArray;
const writeFastConfigOption = session_info.writeFastConfigOption;
const writeUltrafastConfigOption = session_info.writeUltrafastConfigOption;
const writeEffortConfigOption = session_info.writeEffortConfigOption;
const history_replay = @import("../protocol/libfx/history_replay.zig");
const ReplayIds = history_replay.ReplayIds;
const sendCompactionHistory = history_replay.sendCompactionHistory;
const sendAgentHistoryChunk = history_replay.sendAgentHistoryChunk;
const sendAgentHistoryChunkChecked = history_replay.sendAgentHistoryChunkChecked;
const mcp_servers = @import("mcp_servers.zig");
const client_instructions = @import("client_instructions.zig");
const tool_call_identities = @import("../libfx/mcp/mcp.zig").tool_call_identities;
const catalog_state = @import("../libfx/mcp/mcp.zig").catalog_state;
const workspace_binding = @import("workspace_binding.zig");
const server = @import("server.zig");
const session_codec = @import("../libfx/session/session.zig").session_codec;
const session_display_metadata = @import("../libfx/session/session.zig").session_display_metadata;
const session_store = @import("../libfx/session/session.zig").session_store;
const session_adapter = @import("../libfx/session/session.zig").session_adapter;
const session_store_paths = @import("../libfx/session/session.zig").session_store_paths;
const session_child_store = @import("../libfx/session/session.zig").session_child_store;
const js_host_session_store = @import("../libfx/session/session.zig").js_host_session_store;
const session_runtime = @import("../libfx/session/session.zig");
const agent_execution_memory = @import("../libfx/agent/agent.zig").execution_memory;
const tool_dispatch = @import("../libfx/tools/tools.zig").tool_dispatch;
const tool_call_presentation = @import("../protocol/libfx/tool_call_presentation.zig");
const member_tools = @import("member_tools.zig");
const runtime_tool_presentation = @import("../libfx/agent/agent.zig").runtime_tool_presentation;
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_contract = @import("../libfx/mcp/mcp.zig").mcp_contract;
const project_config = @import("../libfx/mcp/mcp.zig").project_config;
const builtin_mcp = @import("../builtins/mcp.zig");
const workspace_config = @import("../libfx/mcp/mcp.zig").workspace_config;
const config_runtime = @import("../core/config/config_runtime.zig");
const permissions = @import("../libfx/permissions/permissions.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const model_capabilities = @import("../libfx/model/model.zig").model_capabilities;
const provider_set = @import("../core/gateway/provider_set.zig");
const host = @import("../libfx/lib.zig").host;
const host_target = @import("shared").target;
const image_attachments = @import("../core/images/image_attachments.zig");
const credentials = @import("../core/auth/credentials.zig");
const model_provider = @import("../libfx/model/model.zig").model_provider;
const mode_registry = @import("../libfx/modes/modes.zig").mode_registry;
const types = @import("shared").types;
const testing_allocator = @import("shared").testing_allocator;
const fake_server = @import("../core/mcp_host/fake_server.zig");
const mcp_runtime = @import("../core/mcp_host/runtime.zig");
const builtin_tools = @import("../builtins/tools.zig");
const context_contract = @import("../libfx/lib.zig").workspace.context_contract;
const test_builtin_gateway = if (builtin.is_test)
    @import("../builtins/gateway.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;

/// The session id a `_sh.fx/session/new` request names, or null when it names none.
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
        state.writer = frame_writer.Writer.initCallback(&fixture, Fixture.write);
        var message: jsonrpc.Message = .{ .params_raw = "{}" };
        try std.testing.expectError(error.OutOfMemory, handler(&state, alloc, &message));
        try std.testing.expectEqual(@as(usize, 0), fixture.writes);
    }
}

/// `_sh.fx/session/new`: creates a session for a host that keeps its own
/// journal, with an id the host may choose, optional hooks, and the host's
/// instructions as ACP's `systemPrompt`.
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
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw, state.extensions.contains(.hooks)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = libfx_hooks.parseErrorMessage(err) }),
    };
    // A host's instructions arrive as ACP's `systemPrompt` in append mode.
    var client_system_prompt = client_instructions.parse(state.alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = client_instructions.parseErrorMessage(err),
        }),
    };
    defer if (client_system_prompt) |text| state.alloc.free(text);
    server.closeSessionsBeforeOpen(state);
    requested_owned = false;
    const session_id = requested orelse try session_store.generateSessionId(alloc);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model = try alloc.dupe(u8, state.selected_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.host.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);

    const start = server.loadStartingMode(state, alloc, state.launch.root);
    const session = try openOneSession(state, .{
        .observer_hooks = observer_hooks,
        .session_id = session_id,
        .model = model,
        .provider = state.provider,
        .mode = start.id,
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .effort = state.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .client_system_prompt = client_system_prompt orelse &.{},
    });
    client_system_prompt = null;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session, observer_hooks);
}

pub fn handleNewWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw, state.extensions.contains(.hooks)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = libfx_hooks.parseErrorMessage(err) }),
    };
    server.closeSessionsBeforeOpen(state);

    var durable = try freshAcpState(state, alloc, state.launch.root);
    var durable_owned = true;
    defer if (durable_owned) durable.deinit(alloc);
    const session_id = try alloc.dupe(u8, durable.id);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model = try alloc.dupe(u8, durable.preferences.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.host.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    const revision = js_host_session_store.commit(alloc, durable, null) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to create session",
        });
    var revision_owned = true;
    defer if (revision_owned) alloc.free(revision);

    const start = server.loadStartingMode(state, alloc, state.launch.root);
    const session = try openOneSession(state, .{
        .session_id = session_id,
        .wasm_state = durable,
        .wasm_revision = revision,
        .model = model,
        .provider = durable.preferences.provider,
        .mode = start.id,
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .effort = state.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
    });
    durable_owned = false;
    revision_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;

    try writeNewSessionResponse(state, alloc, msg, session, observer_hooks);
}

/// Opens a session of the libfx kernel or the web core, which hold one: the
/// open session closes first, and the new one uses the launch workspace.
fn openOneSession(state: *server.ServerState, value: server.ActiveSessionState) !*server.ActiveSessionState {
    server.closeSessionsBeforeOpen(state);
    return server.openSession(state, value, null);
}

pub fn commitWasmSessionLocked(alloc: Allocator, session: *server.ActiveSessionState) !void {
    const base = if (session.wasm_state) |*value| value else return error.SessionPersistenceUnavailable;
    var next = try base.dupe(alloc);
    var next_owned = true;
    defer if (next_owned) next.deinit(alloc);
    const history = try session.session_rt.snapshotHistory(alloc);
    types.freeHistoryTurnSlice(alloc, next.history);
    next.history = history;
    const permission_state = try session.session_rt.snapshotPermissionState(alloc);
    next.permission_state.deinit(alloc);
    next.permission_state = permission_state;
    next.context_history_start = 0;
    next.conversation_language = session.session_rt.languageSnapshot();
    next.updated_at_ms = io_mod.milliTimestamp();
    const model = try alloc.dupe(u8, session.model);
    alloc.free(next.preferences.model);
    next.preferences.model = model;
    next.preferences.provider = session.provider;
    next.preferences.effort = session.effort;
    next.preferences.fast_mode = session.fast_mode;
    // Ultrafast keeps its durable baseline, not the process-local request.

    const revision = try js_host_session_store.commit(alloc, next, session.wasm_revision);
    if (session.wasm_revision) |old| alloc.free(old);
    session.wasm_revision = revision;
    base.deinit(alloc);
    session.wasm_state = next;
    next_owned = false;
}

pub fn commitWasmSession(alloc: Allocator, session: *server.ActiveSessionState) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try commitWasmSessionLocked(alloc, session);
}

pub fn commitWasmUltrafastPreference(alloc: Allocator, session: *server.ActiveSessionState, ultrafast: bool) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const durable = if (session.wasm_state) |*value| value else return error.SessionPersistenceUnavailable;
    const previous = durable.preferences.ultrafast_mode;
    durable.preferences.ultrafast_mode = ultrafast;
    commitWasmSessionLocked(alloc, session) catch |err| {
        durable.preferences.ultrafast_mode = previous;
        return err;
    };
    session.ultrafast_mode = ultrafast;
}

test "ACP ultrafast WASM saves preserve baselines and failed preference writes roll back" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const Host = struct {
        var status: i32 = 0;
        var stored_ultrafast: bool = false;
        var expected_revision_matched: bool = false;

        fn commit(
            _: [*]const u8,
            _: usize,
            bytes: [*]const u8,
            length: usize,
            expected: [*]const u8,
            expected_len: usize,
            revision: [*]u8,
            capacity: usize,
            revision_len: *usize,
        ) callconv(.c) i32 {
            expected_revision_matched = std.mem.eql(u8, expected[0..expected_len], "next");
            if (status != 0) return status;
            var reader = std.Io.Reader.fixed(bytes[0..length]);
            var saved = session_codec.decodeState(std.testing.allocator, &reader, .{}) catch return -1;
            defer saved.deinit(std.testing.allocator);
            stored_ultrafast = saved.preferences.ultrafast_mode;
            if (capacity < 4) return -1;
            @memcpy(revision[0..4], "next");
            revision_len.* = 4;
            return 0;
        }
    };
    @export(&Host.commit, .{ .name = "fx_session_commit" });
    Host.status = 0;
    Host.stored_ultrafast = false;
    Host.expected_revision_matched = false;
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    test_host.cfg = acpSessionTestConfig();
    var state = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
        .configured_model = @constCast("openai/test"),
        .configured_ultrafast_mode = true,
    };
    var active = server.ActiveSessionState{
        .session_id = @constCast("wasm-test"),
        .wasm_state = try freshAcpState(&state, alloc, "/workspace"),
        .model = @constCast("openai/test"),
        .mode = "default",
        .workspace_root = "/workspace",
        .api_key = "",
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .ultrafast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(4),
    };
    active.client_writer = frame_writer.Writer.initCallback(&active, server.forwardToMain);
    defer active.session_rt.deinit(alloc);
    defer active.wasm_state.?.deinit(alloc);
    defer if (active.wasm_revision) |revision| alloc.free(revision);
    try commitWasmSession(alloc, &active);
    try std.testing.expect(Host.stored_ultrafast);
    try std.testing.expect(active.wasm_state.?.preferences.ultrafast_mode);
    try std.testing.expect(!active.ultrafast_mode);
    try commitWasmUltrafastPreference(alloc, &active, false);
    try std.testing.expect(!Host.stored_ultrafast);
    try std.testing.expect(!active.wasm_state.?.preferences.ultrafast_mode);
    for ([_]i32{ -2, -1 }) |status| {
        Host.status = status;
        try std.testing.expectError(
            if (status == -2) error.SessionRevisionConflict else error.SessionStoreUnavailable,
            commitWasmUltrafastPreference(alloc, &active, true),
        );
        try std.testing.expect(!active.ultrafast_mode);
        try std.testing.expect(!active.wasm_state.?.preferences.ultrafast_mode);
        try std.testing.expect(!Host.stored_ultrafast);
        try std.testing.expect(Host.expected_revision_matched);
        try std.testing.expectEqualStrings("next", active.wasm_revision.?);
    }
    Host.status = 0;
    try commitWasmUltrafastPreference(alloc, &active, true);
    try std.testing.expect(active.ultrafast_mode);
    try std.testing.expect(active.wasm_state.?.preferences.ultrafast_mode);
    Host.status = -2;
    try std.testing.expectError(error.SessionRevisionConflict, commitWasmUltrafastPreference(alloc, &active, false));
    try std.testing.expect(active.ultrafast_mode);
    try std.testing.expect(active.wasm_state.?.preferences.ultrafast_mode);
    try std.testing.expect(Host.stored_ultrafast);
    Host.status = 0;
    active.ultrafast_mode = false;
    try commitWasmSession(alloc, &active);
    try std.testing.expect(Host.stored_ultrafast);
}

pub fn handleNewSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw, state.extensions.contains(.hooks)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = libfx_hooks.parseErrorMessage(err) }),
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
    const workspace_root = if (workspace) |binding| binding.root else state.launch.root;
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
    if (!state.host.cfg.allowsAcpMcp() and mcp_configs.items.items.len > 0) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "MCP servers are unavailable in this runtime",
        });
    }
    if (state.host.cfg.allowsAcpMcp()) {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.host.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(try server.pendingMember(state)),
        );
    }
    defer if (state.host.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.host.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.host.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.host.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const v2_store = server.sessionsStore(state.host) orelse return state.writer.writeError(alloc, msg.id, .{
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

/// What a new session starts on: its model, effort and speeds. A session in
/// another folder takes the model that folder saves for the connection's
/// provider, with the fast and Ultrafast settings that go with it, and that
/// folder's effort. The connection's own values stay where a process override
/// (`--model`, `FX_MODEL`, `--effort`, `--fast`, the Ultrafast override) chose
/// them, for a session in the launch folder, which `initialize` read, and when
/// the folder saves no model for the provider. Where nothing chose the model,
/// the session starts on the model the connection's Token Pass answer gives new
/// sessions, as `initialize` does. When the launch folder chose the
/// connection's model and nothing chose the folder's, it starts on the Token
/// Pass default when `has_pass`, as the TUI starts there. The strings are
/// borrowed from `state` and `workspace`.
const NewSessionChoice = struct {
    configured_model: []u8,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
    configured_ultrafast_mode: bool,
};

fn newSessionChoice(state: *const server.ServerState, workspace: ?*const workspace_binding.Binding, has_pass: bool) NewSessionChoice {
    var choice = NewSessionChoice{
        .configured_model = state.configured_model,
        .model = state.selected_model,
        .effort = state.effort,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .configured_ultrafast_mode = state.configured_ultrafast_mode,
    };
    const binding = workspace orelse return choice;
    if (std.mem.eql(u8, binding.root, state.launch.root)) return choice;
    if (state.host.cfg.effort_override == null) choice.effort = binding.folder.effort;
    if (state.process_model_override) return choice;
    const folder = binding.model orelse return choice;
    var fast_mode = folder.fast_mode;
    var ultrafast_mode = folder.configured_ultrafast_mode;
    choice.configured_model = folder.model;
    choice.configured_ultrafast_mode = folder.configured_ultrafast_mode;
    choice.model = folder.model;
    if (folder.source == .compiled_default) {
        const pass = if (state.token_pass_start) |start| start.has_pass else has_pass;
        choice.model = if (state.token_pass_start != null) state.selected_model else server.tokenPassStartModel(folder.model, pass);
        // Token Pass credit pays only for standard speed (`applyTokenPassStartModel`).
        if (pass) {
            fast_mode = false;
            ultrafast_mode = false;
        }
    }
    if (state.host.cfg.fast_override == null) choice.fast_mode = fast_mode;
    if (state.process_ultrafast_override == null) choice.ultrafast_mode = ultrafast_mode;
    return choice;
}

/// Whether a new session's start model follows the team's Token Pass answer
/// though the connection's does not: a Gateway session in another folder
/// where nothing chose the model, on a connection whose launch folder chose
/// one, so `initialize` recorded no Token Pass start.
fn folderStartFollowsTokenPass(state: *const server.ServerState, workspace: ?*const workspace_binding.Binding) bool {
    if (state.provider != .gateway or state.token_pass_start != null or state.process_model_override) return false;
    const binding = workspace orelse return false;
    if (std.mem.eql(u8, binding.root, state.launch.root)) return false;
    const folder = binding.model orelse return false;
    return folder.source == .compiled_default;
}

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
    defer if (state.host.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const workspace_root = if (start.workspace) |binding| binding.root else state.launch.root;
    // The new session copies the selected model below, so it starts on the
    // Token Pass default when the team has one.
    const folder_follows_pass = folderStartFollowsTokenPass(state, start.workspace);
    try server.awaitTokenPassForSessionStart(state, state.token_pass_start != null or folder_follows_pass);
    const choice = newSessionChoice(state, start.workspace, folder_follows_pass and server.teamHasTokenPass(state));
    const v2 = session_adapter.Session.create(alloc, v2_store, workspace_root, .acp, .{
        .preferences = .{
            .provider = state.provider,
            .model = choice.configured_model,
            .effort = choice.effort,
            .fast_mode = choice.fast_mode,
            .ultrafast_mode = choice.configured_ultrafast_mode,
        },
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    }) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to create session" });
    var v2_owned = true;
    defer if (v2_owned) v2.close();
    if (start.client_system_prompt.*) |text| {
        v2.setClientPrompt(text) catch |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
        };
    }
    const session_id = try alloc.dupe(u8, v2.id());
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model_copy = try alloc.dupe(u8, choice.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.host.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    session_rt.configureWebFetchArtifactBlobs(alloc, try v2.childCapability(), v2.id());
    // Every other open session runs on (`tests/tla/acp/AcpSessions.tla`
    // OthersUntouched).
    const session = activateSession(state, .{
        .session_id = session_id,
        .v2 = v2,
        .model = model_copy,
        .provider = state.provider,
        .fast_mode = choice.fast_mode,
        .ultrafast_mode = choice.ultrafast_mode,
        .effort = choice.effort,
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
    v2_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session, start.observer_hooks);
}

fn writeNewSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *server.ActiveSessionState,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    try server.loadCatalogForSession(state, session);
    setObserverHooks(session, observer_hooks);
    const session_id = session.session_id;
    // Read before the catalog lock, which is below `subagent_authority_mutex` in the order.
    const mode_id = server.liveSessionModeId(state.host, session);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    {
        // Another client of the session may change its provider and model meanwhile.
        session.settings_mutex.lockUncancelable(io_mod.getIo());
        defer session.settings_mutex.unlock(io_mod.getIo());
        server.lockCatalog(state.host);
        defer server.unlockCatalog(state.host);
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &out.writer);
        try out.writer.writeAll(",\"configOptions\":[");
        if (comptime !host_target.is_wasm) {
            try writeProviderConfigOption(&out.writer, session.provider, state.configuredProviders().definitions);
            try out.writer.writeAll(",");
        }
        try writeModelConfigOption(
            &out.writer,
            session.model,
            state.host.capability_resolver.catalogEntries(),
        );
        try out.writer.writeAll(",");
        try writeModeConfigOption(
            &out.writer,
            state.host.cfg.mode_registry,
            mode_id,
            state.extensions.contains(.permission_mode),
        );
        if (effortConfigState(state, session)) |config| {
            try out.writer.writeAll(",");
            try writeEffortConfigOption(&out.writer, config.efforts, config.current);
        }
        if (fastConfigState(state, session)) |current| {
            try out.writer.writeAll(",");
            try writeFastConfigOption(&out.writer, current);
        }
        if (ultrafastConfigState(state, session)) |current| {
            try out.writer.writeAll(",");
            try writeUltrafastConfigOption(&out.writer, current);
        }
    }
    try out.writer.writeAll("],\"modes\":{\"currentModeId\":");
    try writeJsonStr(mode_id, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.host.cfg.mode_registry);
    try out.writer.writeByte('}');
    try out.writer.writeByte('}');

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    // The opener's list of clients follows its answer.
    server.releaseOpenerListHold(state, session);
    {
        // A new session is idle, and its state follows the answer that gives the client its id.
        var audience = server.lockAudience(session);
        defer audience.unlock();
        try server.writeStateToOpenerLocked(session, &state.writer, state.extensions, alloc);
    }

    try sendAvailableCommands(state, alloc, session_id, "[]");
}

pub fn handleLoadWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw, state.extensions.contains(.hooks)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = libfx_hooks.parseErrorMessage(err) }),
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

    if (server.findSession(state, session_id)) |active| {
        var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
        defer sources.deinit(alloc);
        // Only this connection's session can be open here, so it is the main record.
        const member = server.holdMain(active);
        defer member.drop();
        for (active.session_rt.agent.history.items, 0..) |turn, index| try sendHistoryTurnAsUpdates(member, active, alloc, &sources, turn, index + 1);
        try sendSessionInfoUpdate(member, active, alloc, !server.sessionPromptRunning(active));
        return writeLoadSessionResponse(state, alloc, msg, active, observer_hooks);
    }

    var loaded = (js_host_session_store.load(alloc, session_id) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Session could not be loaded" })) orelse
        return state.writer.writeError(alloc, msg.id, jsonrpc.sessionNotFound("Session not found", session_id));
    var loaded_owned = true;
    defer if (loaded_owned) loaded.deinit(alloc);
    const sid_copy = try alloc.dupe(u8, loaded.state.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    if (loaded.state.preferences.provider != .gateway) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Subscription models are unavailable in this WASM runtime",
        });
    }
    const model_copy = try alloc.dupe(u8, loaded.state.preferences.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.host.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        loaded.state.conversation_language,
        loaded.state.history,
        loaded.state.permission_state,
    );

    const start = server.loadStartingMode(state, alloc, state.launch.root);
    const session = try openOneSession(state, .{
        .session_id = sid_copy,
        .wasm_state = loaded.state,
        .wasm_revision = loaded.revision,
        .model = model_copy,
        .provider = loaded.state.preferences.provider,
        .mode = start.id,
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = loaded.state.preferences.fast_mode,
        .ultrafast_mode = restoredUltrafastMode(state, loaded.state.preferences.ultrafast_mode),
        .effort = loaded.state.preferences.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
    });
    loaded_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    // The session was just opened by this connection, so it is the main record.
    const member = server.holdMain(session);
    defer member.drop();
    for (session.session_rt.agent.history.items, 0..) |turn, index| try sendHistoryTurnAsUpdates(member, session, alloc, &sources, turn, index + 1);
    try sendSessionInfoUpdate(member, session, alloc, true);
    try writeLoadSessionResponse(state, alloc, msg, session, observer_hooks);
}

pub fn handleListWasmSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const entries = js_host_session_store.list(alloc) catch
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
        try writeJsonStr(state.launch.root, &out.writer);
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

/// Deletes a saved session for ACP's `session/delete`. Deleting a session
/// that doesn't exist succeeds, as ACP v1 says; the host's store removes an
/// absent id without error.
pub fn handleDeleteWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing params" });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const value = if (parsed.value == .object) parsed.value.object.get("sessionId") else null;
    const session_id = if (value) |id| if (id == .string) id.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" }) else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    js_host_session_store.remove(session_id) catch return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to remove session" });
    if (server.findSession(state, session_id)) |active| server.closeSession(state, active);
    try state.writer.writeResponse(alloc, msg.id, "{}");
}

const RestoreKind = session_join.RestoreKind;

pub fn handleLoadSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .load);
}

pub fn handleResumeSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .reconnect);
}

/// Follows `session_id` when another connection of this process has it open,
/// instead of opening the store again. Returns false when no other connection
/// has it, so the request takes the normal path.
///
/// The join holds a use of the session (`SharedSessions.retain`), which keeps it alive, and
/// no lock that the whole process shares, so a join that waits for its client delays no
/// other session. A close takes the session out of the table and then waits for the use;
/// a join whose session's close was decided is refused. The join writes the answer after
/// the replay and before the connection goes live, so a follower's answer always comes
/// before its first live update (`joinSession`).
/// The request's `systemPrompt` applies as it does on a load of an open session, from the
/// next turn. Its hooks are traced and not applied: a follower only watches the session.
fn followSharedSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
    kind: RestoreKind,
    observer_hooks: ?libfx_hooks.Config,
    requested_system_prompt: ?[]const u8,
) !bool {
    // A follow exists only where `server.follow_supported` holds.
    if (comptime !server.follow_supported) return false;
    const shared = &state.host.shared;
    // `tests/tla/acp/AcpSessionReaders.tla` BeginRequest: a follower's request retains the session.
    const session = shared.retain(session_id) orelse {
        // The owner closed it, so this connection's older follow of it has ended.
        server.forgetFollowing(state, session_id);
        return false;
    };
    defer shared.release(session);
    const main_record = server.holdMain(session);
    defer main_record.drop();
    if (main_record.connection_id == state.connection_id) return false;
    // A session whose close has begun takes no joiner, and its request changes nothing. `joinSession`
    // looks again in the hold that lists the joiner.
    if (server.closeDecided(session)) {
        try state.writer.writeError(alloc, msg.id, server.closingSessionRefused(session_id));
        return true;
    }
    if (requested_system_prompt) |text| switch (commitClientSystemPrompt(session, text)) {
        .unchanged, .applied => {},
        .save_failed => |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            try state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
            return true;
        },
    };
    traceIgnoredFollowerHooks(session, observer_hooks);
    // Built before the join takes `session_write_mutex`: building takes `settings_mutex`, which comes first in the lock order.
    const answer = try buildSessionAnswer(state, alloc, session, session.workspace_root);
    defer alloc.free(answer);
    var join_context = JoinContext{ .state = state, .session = session };
    try session_join.joinSession(joinViewFor(&join_context), alloc, msg.id, kind, answer);
    return true;
}

/// Traces the hooks of a join request that a follower does not apply: a follower only
/// watches the session, so it never changes the session's hooks.
fn traceIgnoredFollowerHooks(session: *server.ActiveSessionState, observer_hooks: ?libfx_hooks.Config) void {
    if (observer_hooks != null) debug_trace.logf("acp", "event=follower_change_ignored session={s} field=hooks", .{session.session_id});
}

/// What a join reads of the server's state. `join_ops` acts on it through the view that `joinViewFor`
/// builds, so the join's order stays in `session_join.zig`.
const JoinContext = struct {
    state: *server.ServerState,
    session: *server.ActiveSessionState,
};

fn joinContextOf(ctx: *anyopaque) *JoinContext {
    return @ptrCast(@alignCast(ctx));
}

fn joinerMember(joiner: session_join.Joiner) *server.Member {
    return @ptrCast(@alignCast(joiner.handle.?));
}

fn joinViewFor(join_context: *JoinContext) session_join.View {
    return .{
        .context = join_context,
        .ops = &join_ops,
        .session_id = join_context.session.session_id,
        .running_copy = &join_context.session.turn.running_copy,
        .writer = &join_context.state.writer,
        .member_alloc = join_context.state.host.alloc,
    };
}

fn joinLockAudience(ctx: *anyopaque) void {
    joinContextOf(ctx).session.audience_mutex.lockUncancelable(io_mod.getIo());
}

fn joinUnlockAudience(ctx: *anyopaque) void {
    joinContextOf(ctx).session.audience_mutex.unlock(io_mod.getIo());
}

fn joinCloseDecided(ctx: *anyopaque) bool {
    return joinContextOf(ctx).session.close_decided;
}

fn joinReserveMember(ctx: *anyopaque) Allocator.Error!void {
    const jc = joinContextOf(ctx);
    return server.reserveMemberLocked(jc.session, jc.state.host.alloc);
}

fn joinMakeJoiner(ctx: *anyopaque, alloc: Allocator) anyerror!session_join.Joiner {
    const jc = joinContextOf(ctx);
    try jc.state.memberships.ensureUnusedCapacity(jc.state.alloc, 1);
    const member = try server.newMember(alloc, jc.state);
    var joiner = member.joiner();
    joiner.handle = member;
    return joiner;
}

fn joinDestroyJoiner(_: *anyopaque, joiner: session_join.Joiner) void {
    joinerMember(joiner).destroy();
}

fn joinListPending(ctx: *anyopaque, joiner: session_join.Joiner) bool {
    const member = joinerMember(joiner);
    member.pending = .{ .alloc = member.alloc };
    // Its first list is written before its answer (`joinCaptureClientsList`), not by a flush.
    member.list_held = true;
    return server.listMemberLocked(joinContextOf(ctx).session, member);
}

fn joinCaptureClientsList(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator) anyerror!?[]u8 {
    var audience: server.Audience = .{ .session = joinContextOf(ctx).session };
    return audience.captureJoinerList(joinerMember(joiner), alloc);
}

/// fx acp's commit saves a turn and frees its copy in one hold of `audience_mutex` (`prompt.zig`
/// persistAcpHistoryTurn), so the count read in this hold falls between saved turns. A session
/// with no log counts its turns in memory.
fn joinRecordPosition(ctx: *anyopaque) u64 {
    const session = joinContextOf(ctx).session;
    if (session.v2) |v2| return v2.recordCount();
    return session.session_rt.agent.history.items.len;
}

fn joinCaptureState(ctx: *anyopaque) sh_fx.SessionState {
    return joinContextOf(ctx).session.reported_state;
}

fn joinGoLive(ctx: *anyopaque, joiner: session_join.Joiner) bool {
    var audience: server.Audience = .{ .session = joinContextOf(ctx).session };
    return audience.goLive(joiner.connection_id);
}

fn joinUnlistJoiner(ctx: *anyopaque, connection_id: server.ConnectionId) void {
    _ = server.removeMemberLocked(joinContextOf(ctx).session, connection_id);
}

fn joinAddMembership(ctx: *anyopaque, joiner: session_join.Joiner) void {
    const jc = joinContextOf(ctx);
    server.addMembershipLocked(jc.state, jc.session, joinerMember(joiner));
}

fn joinDropOpenPermission(ctx: *anyopaque, connection_id: server.ConnectionId) void {
    server.dropOpenPermissionCopies(joinContextOf(ctx).session, connection_id);
}

fn joinClaimOpenPermission(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator) anyerror!?session_join.ClaimedQuestion {
    return server.claimOpenPermissionQuestion(joinContextOf(ctx).session, joinerMember(joiner), alloc);
}

fn joinWriteOpenPermission(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator, question: session_join.ClaimedQuestion) anyerror!void {
    try server.writeClaimedPermissionQuestion(joinContextOf(ctx).session, joinerMember(joiner), alloc, question);
}

fn joinFlushClientsList(ctx: *anyopaque) void {
    server.flushClientsListLocked(joinContextOf(ctx).session);
}

/// A saved log is read up to `position` with no lock held. A session with no log keeps its turns in
/// memory, which its turn changes under `session_write_mutex`, so that walk holds it.
fn joinSendSavedHistory(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator, position: u64) anyerror!void {
    const session = joinContextOf(ctx).session;
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    const in_memory = session.v2 == null;
    if (in_memory) session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer if (in_memory) session.session_write_mutex.unlock(io_mod.getIo());
    var replay_host = FxReplayHost.forSession(joinerMember(joiner), session, alloc, &sources);
    replay_host.saved = session.v2;
    replay_host.position = position;
    replay_host.turns = session.session_rt.agent.history.items;
    try history_replay.sendSavedHistory(replay_host.view(joinerMember(joiner), session.session_id), alloc);
}

fn joinSendSessionInfo(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator) anyerror!void {
    try sendSessionInfoUpdate(joinerMember(joiner), joinContextOf(ctx).session, alloc, false);
}

const join_ops: session_join.View.Ops = .{
    .lock_audience = joinLockAudience,
    .unlock_audience = joinUnlockAudience,
    .close_decided = joinCloseDecided,
    .reserve_member = joinReserveMember,
    .make_joiner = joinMakeJoiner,
    .destroy_joiner = joinDestroyJoiner,
    .list_pending = joinListPending,
    .unlist_joiner = joinUnlistJoiner,
    .record_position = joinRecordPosition,
    .capture_state = joinCaptureState,
    .claim_open_permission = joinClaimOpenPermission,
    .write_open_permission = joinWriteOpenPermission,
    .drop_open_permission = joinDropOpenPermission,
    .go_live = joinGoLive,
    .capture_clients_list = joinCaptureClientsList,
    .add_membership = joinAddMembership,
    .flush_clients_list = joinFlushClientsList,
    .send_saved_history = joinSendSavedHistory,
    .send_session_info = joinSendSessionInfo,
};

fn handleRestoreSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw, state.extensions.contains(.hooks)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = libfx_hooks.parseErrorMessage(err) }),
    };
    // ACP v1: a prompt the session cannot apply fails the request before any
    // restore side effect. One that differs from the stored prompt replaces it
    // (`tests/tla/acp/AcpSystemPrompt.tla` RefusalChangesNothing and
    // LoadAppliesPrompt).
    var requested_system_prompt = client_instructions.parse(state.alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = client_instructions.parseErrorMessage(err),
        }),
    };
    defer if (requested_system_prompt) |text| state.alloc.free(text);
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

    // A session open on this connection is reused once the request checks
    // out, before any server starts (`tests/tla/acp/AcpSessions.tla`
    // ReuseKeepsTurn). It keeps its workspace, so none is staged.
    const open_session = server.findSession(state, session_id);
    // Another connection of this process may own the session: follow it, and read
    // neither this request's workspace nor its MCP servers, which the session keeps.
    if (open_session == null) {
        if (try followSharedSession(state, alloc, msg, session_id, kind, observer_hooks, requested_system_prompt)) return;
    }
    var workspace = if (open_session != null) null else workspace_binding.prepare(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (workspace) |*binding| binding.deinit(alloc);
    const workspace_root = if (workspace) |binding| binding.root else state.launch.root;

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
    if (!state.host.cfg.allowsAcpMcp() and mcp_configs.items.items.len > 0) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "MCP servers are unavailable in this runtime",
        });
    }
    if (open_session) |open| {
        return reuseOpenSession(state, alloc, msg, open, kind, &mcp_configs, observer_hooks, &requested_system_prompt);
    }
    if (state.host.cfg.allowsAcpMcp()) {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.host.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(try server.pendingMember(state)),
        );
    }
    defer if (state.host.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.host.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.host.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.host.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();

    var v2: ?*session_adapter.Session = null;
    var v2_owned = true;
    defer if (v2_owned) if (v2) |value| value.close();
    var v2_resumed: ?session_adapter.Resumed = null;
    defer if (v2_resumed) |*value| value.deinit(alloc);
    const v2_store = server.sessionsStore(state.host) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.internal_error,
        .message = "Session store not available",
    });
    {
        // Converting a v1 session can be slow; the client is told why (D61).
        var notice: ConversionNotice = .{ .state = try server.pendingMember(state), .alloc = alloc, .session_id = session_id };
        v2_store.notice = .{ .context = &notice, .emit = ConversionNotice.emit };
        defer v2_store.notice = null;
        v2 = session_adapter.Session.resumeSession(alloc, v2_store, .{ .id = session_id }, workspace_root, .acp) catch |err|
            return handleLoadFailure(state, alloc, msg, session_id, err);
        v2_resumed = v2.?.durableState(alloc, workspace_root) catch |err|
            return handleLoadFailure(state, alloc, msg, session_id, err);
    }
    const durable: *const session_codec.DurableSessionState = &v2_resumed.?.state;

    const sid_copy = try alloc.dupe(u8, durable.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    const effective_provider = if (state.process_provider_override)
        state.provider
    else
        durable.preferences.provider;
    const effective_model = if (state.process_model_override or state.process_provider_override)
        state.selected_model
    else
        durable.preferences.model;
    var staged_credential = server.prepareStagingCredential(state, effective_provider) catch |err| {
        if (err == error.GoogleSignInRequired) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = credentials.google_sign_in_required_message,
            });
        }
        if (err == error.GoogleSessionDamaged) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = credentials.google_session_damaged_message,
            });
        }
        if (err != error.ProviderCredentialUnavailable) return err;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = server.missingCredentialMessage(effective_provider),
        });
    };
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    const model_copy = try alloc.dupe(u8, effective_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);

    var session_rt = session_runtime.SessionRuntime.init(state.host.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        durable.conversation_language,
        durable.history,
        durable.permission_state,
    );
    // Read before the session opens, so an unreadable prompt fails this
    // restore with nothing opened.
    var client_system_prompt: ?[]u8 = restoredClientSystemPrompt(state.alloc, v2.?) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A supplied prompt replaces one that can't be read.
        error.ClientSystemPromptUnreadable => if (requested_system_prompt == null) return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session client system prompt could not be restored",
        }) else null,
    };
    defer if (client_system_prompt) |text| state.alloc.free(text);
    if (requested_system_prompt) |text| {
        // The session writes nothing for the prompt it already holds.
        v2.?.setClientPrompt(text) catch |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
        };
        if (client_system_prompt) |old| state.alloc.free(old);
        client_system_prompt = text;
        requested_system_prompt = null;
    }
    // The session's downloads are its blobs (D44).
    session_rt.configureWebFetchArtifactBlobs(alloc, try v2.?.childCapability(), v2.?.id());
    const session = activateSession(state, .{
        .session_id = sid_copy,
        .v2 = v2.?,
        .model = model_copy,
        .provider = effective_provider,
        .credential = if (staged_credential) |*credential| credential else null,
        .fast_mode = durable.preferences.fast_mode,
        .ultrafast_mode = restoredUltrafastMode(state, durable.preferences.ultrafast_mode),
        .effort = durable.preferences.effort,
        .session_rt = session_rt,
        .mcp_host = session_host,
        .client_system_prompt = client_system_prompt,
        .workspace = if (workspace) |*binding| binding else null,
    }) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    client_system_prompt = null;
    v2_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    // One map, so a recovered read can name a call from an earlier turn.
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    if (kind.replaysHistory()) {
        const main = server.holdMain(session);
        defer main.drop();
        try sendActiveHistoryUpdates(main, session, alloc, &sources);
    }
    const info_main = server.holdMain(session);
    defer info_main.drop();
    try notifyPendingAcceptedInputs(info_main, session, alloc);
    try sendSessionInfoUpdate(info_main, session, alloc, true);

    try writeLoadSessionResponse(state, alloc, msg, session, observer_hooks);
}

/// What `commitClientSystemPrompt` did with a client system prompt.
const ClientPromptCommit = union(enum) {
    /// The session already had this prompt, so nothing was written.
    unchanged,
    applied,
    save_failed: anyerror,
};

/// Stores `text` as the session's client system prompt, from the next turn, whether or
/// not a turn runs. The caller keeps `text`. Both locks are held until the field is set,
/// so two loads cannot leave the saved prompt and the live one different. A turn copies
/// the field under `settings_mutex`, so a running turn keeps the prompt it started with.
/// The line lock is not taken. The field is owned by the owner's allocator, which frees it.
fn commitClientSystemPrompt(session: *server.ActiveSessionState, text: []const u8) ClientPromptCommit {
    const io = io_mod.getIo();
    // Settings come first, then the write lock. Every other path takes them in this
    // order (the comment on `settings_mutex` in server.zig says so). Taking the write
    // lock first would let two threads each hold one lock and wait for the other.
    session.settings_mutex.lockUncancelable(io);
    defer session.settings_mutex.unlock(io);
    session.session_write_mutex.lockUncancelable(io);
    defer session.session_write_mutex.unlock(io);
    if (std.mem.eql(u8, session.client_system_prompt, text)) return .unchanged;
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const owner_alloc = main_record.alloc;
    const owned = owner_alloc.dupe(u8, text) catch |err| return .{ .save_failed = err };
    if (session.v2) |v2| v2.setClientPrompt(text) catch |err| {
        owner_alloc.free(owned);
        return .{ .save_failed = err };
    };
    if (session.client_system_prompt.len > 0) owner_alloc.free(session.client_system_prompt);
    session.client_system_prompt = owned;
    return .applied;
}

/// `session/load` or `session/resume` of a session open on this connection
/// reuses it: its turn, mode, and subagents keep running, and load replays
/// its saved history again. The open session keeps its workspace, so a
/// request that names another one fails. A new system prompt applies at the
/// next turn, so it fails while a turn runs.
///
/// The request's MCP servers apply in place (`Host.reload`): a server whose
/// config is the same keeps running with its calls, a removed or changed one
/// stops and ends its calls cancelled, and a session with no servers gets its
/// first ones. The running turn and the working subagents hold the host in
/// their tool context, so it is never replaced.
///
/// A subagent that waits on an approval is stopped, as a reload always did,
/// since in ACP an approval reaches no client and the wait would last until
/// the child's turn ends. Its work ends interrupted and owes its report. The
/// other subagents go on.
fn reuseOpenSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *server.ActiveSessionState,
    kind: RestoreKind,
    mcp_configs: *mcp_servers.OwnedServerConfigs,
    observer_hooks: ?libfx_hooks.Config,
    requested_system_prompt: *?[]u8,
) !void {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const root = workspace_binding.resolveRoot(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (root) |path| alloc.free(path);
    if (root) |path| if (!std.mem.eql(u8, path, session.workspace_root)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Session is open in another workspace",
        });
    };
    if (requested_system_prompt.*) |text| switch (commitClientSystemPrompt(session, text)) {
        .unchanged, .applied => {},
        .save_failed => |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
        },
    };
    // History in memory changes as a turn runs; the saved history doesn't.
    // A stale answer here is harmless: the replay below checks again under the line lock.
    if (kind.replaysHistory() and session.v2 == null and server.sessionPromptRunning(session)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Prompt already in progress",
        });
    }
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    // The host is freed only in the session's close (`stopSubagentHost`), which starts only when no member
    // is listed, so a member's reload reads it without the lock.
    if (state.host.cfg.allowsNativeTools()) if (session.subagent_host) |subagents| {
        @import("../protocol/libfx/prompt_test_controls.zig").noteSubagentHostInHand(subagents);
        const interrupted = subagents.interruptApprovalWaits();
        if (interrupted > 0) {
            debug_trace.logf("acp", "event=reload_interrupted_approval_waits session={s} count={d} reason=approval_reaches_no_client", .{ session.session_id, interrupted });
        }
    };
    if (state.host.cfg.allowsAcpMcp()) {
        try appendMcpConfigs(state, alloc, msg.params_raw, session.workspace_root, mcp_configs);
        if (session.mcp_host) |h| {
            debug_trace.logf("acp", "event=reload_mcp_in_place session={s}", .{session.session_id});
            mcp_servers.reloadHost(alloc, h, mcp_configs) catch |err| {
                debug_trace.logf("acp", "event=reload_mcp_in_place_failed session={s} err={s}", .{ session.session_id, @errorName(err) });
                const message = try alloc.print("MCP servers could not be reloaded: {s}", .{@errorName(err)});
                defer alloc.free(message);
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = message,
                });
            };
        } else {
            var preparation = try mcp_servers.prepare(
                alloc,
                mcp_configs,
                session.workspace_root,
                state.client_elicitation,
                server.legacyUrlCompletionSink(main_record),
            );
            defer preparation.deinit(alloc);
            switch (preparation) {
                .none, .host => {},
                .failed => |message| return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_params,
                    .message = message,
                }),
            }
            if (preparation.takeHost()) |first| {
                // A subagent's turn reads the session's host under this lock when it starts.
                state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
                defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
                session.mcp_host = first;
            }
        }
    }
    // A session whose host did not build when it opened gets one now, as
    // every reload gave it before.
    if (state.host.cfg.allowsNativeTools() and session.subagent_host == null) server.enableSubagentHost(session);
    if (kind.replaysHistory()) {
        // A turn may have started since the check above, so the replay checks again.
        const replayed = try replayHistoryIfIdle(session, alloc, &sources);
        if (!replayed) return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Prompt already in progress",
        });
    }
    const info_main = server.holdMain(session);
    defer info_main.drop();
    const idle = !server.sessionPromptRunning(session);
    // A running turn still delivers the prompts accepted during it, so only an
    // idle session has inputs to report and withdraw.
    if (idle) try notifyPendingAcceptedInputs(info_main, session, alloc);
    try sendSessionInfoUpdate(info_main, session, alloc, idle);
    return writeLoadSessionResponse(state, alloc, msg, session, observer_hooks);
}

/// Sets the hooks the session's next turn reports to. Turns read them as
/// they start, under the same lock, and subagents under the authority lock.
fn setObserverHooks(session: *server.ActiveSessionState, observer_hooks: ?libfx_hooks.Config) void {
    // The main record is held first: its hold takes the audience lock, and its unlock may send the
    // list of clients, which is no work for the line lock to wait on (see `session_write_mutex`
    // in server.zig for the order).
    const main_record = server.holdMain(session);
    defer main_record.drop();
    server.lockLine(session);
    defer session.turn.waiting_prompts.unlock();
    // The session's subagents read them under the authority lock.
    const state = main_record;
    state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
    session.observer_hooks = observer_hooks;
}

/// Test only: `setObserverHooks`, for the lock order tests in server.zig.
pub fn setObserverHooksForTest(session: *server.ActiveSessionState, observer_hooks: ?libfx_hooks.Config) void {
    if (comptime !builtin.is_test) return;
    setObserverHooks(session, observer_hooks);
}

/// Adds the project's MCP servers after the request's own, and the user's profile servers too when the client sets
/// `sh.fx/profileMcpServers` in the params' `_meta`. ACP sessions otherwise use only client-supplied and approved project
/// servers. With the profile, the servers are the ones the terminal app runs: an entry fx can't read is skipped, `${VAR}`
/// is expanded, a name a terminal can't print is skipped, and the host keeps a note for each skip
/// (`builtin_mcp.composeHostConfigs`). Request entries win name collisions, and profile entries win over project entries.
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
    const home = state.host.cfg.home_override orelse io_mod.homeDir() orelse {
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
    if (comptime !build_options.libfx) {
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
    if (comptime !build_options.libfx) {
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
    return acp_types.metaBool(parsed.value.object, "sh.fx/profileMcpServers") orelse false;
}

/// The session's project servers, which run in its workspace, and the notes for the entries fx skipped. Empty when the
/// project's choices can't be read.
fn loadProjectMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    workspace_root: []const u8,
) !project_config.WorkspaceParseResult {
    var choices = if (state.host.cfg.home_override) |home|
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
    for (workspace.diagnostics.items) |diagnostic| {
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
    // Project servers run in the session's workspace, which a client `cwd`
    // may have moved away from the directory fx was launched in.
    for (workspace.configs.items) |*config| {
        if (config.transport != .stdio or config.cwd != null) continue;
        config.cwd = try alloc.dupe(u8, workspace_root);
    }
    return workspace;
}

fn sameSessionId(active_session_id: []const u8, requested_session_id: []const u8) bool {
    return std.mem.eql(u8, active_session_id, requested_session_id);
}

fn writeLoadSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *server.ActiveSessionState,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    setObserverHooks(session, observer_hooks);
    const answer = try buildSessionAnswer(state, alloc, session, null);
    defer alloc.free(answer);
    // A session this request opens lists its opener before the answer.
    server.releaseOpenerListHold(state, session);
    {
        // The current state comes after the replay and before the answer, so the client never holds an old one.
        var audience = server.lockAudience(session);
        defer audience.unlock();
        try server.writeStateToOpenerLocked(session, &state.writer, state.extensions, alloc);
    }
    try state.writer.writeResponse(alloc, msg.id, answer);
}

/// The answer to a load or resume of `session`: its options and modes. A session
/// this connection follows also gets `_meta["sh.fx/cwd"]`, its folder. The caller
/// frees the bytes.
fn buildSessionAnswer(
    state: *server.ServerState,
    alloc: Allocator,
    session: *server.ActiveSessionState,
    folder: ?[]const u8,
) ![]u8 {
    try server.loadCatalogForSession(state, session);
    // Read before `settings_mutex` and the catalog lock, so the mode's lock is not taken under the catalog's.
    const mode_id = server.liveSessionModeId(state.host, session);
    // A running turn may pick or renew its credential; settings_mutex orders this read against those writes.
    session.settings_mutex.lockUncancelable(io_mod.getIo());
    defer session.settings_mutex.unlock(io_mod.getIo());
    server.lockCatalog(state.host);
    defer server.unlockCatalog(state.host);
    return session_join.writeAnswer(alloc, .{
        .mode_id = mode_id,
        .provider = session.provider,
        .provider_definitions = if (comptime host_target.is_wasm) null else state.configuredProviders().definitions,
        .model = session.model,
        .model_catalog = state.host.capability_resolver.catalogEntries(),
        .mode_registry = state.host.cfg.mode_registry,
        .permission_mode = state.extensions.contains(.permission_mode),
        .effort = effortConfigState(state, session),
        .fast = fastConfigState(state, session),
        .ultrafast = ultrafastConfigState(state, session),
    }, folder);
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
    const model = try alloc.dupe(u8, state.configured_model);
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
            .provider = state.provider,
            .model = model,
            .effort = state.effort,
            .fast_mode = state.fast_mode,
            .ultrafast_mode = state.configured_ultrafast_mode,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

fn restoredUltrafastMode(state: *const server.ServerState, preference: bool) bool {
    return state.process_ultrafast_override orelse preference;
}

const SessionActivation = struct {
    session_id: []u8,
    v2: *session_adapter.Session,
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
};

/// Returns the owned persisted client prompt of a restored session, or an
/// empty slice when it has none. A stored prompt that cannot be read fails
/// the restore instead of running the session without the client's
/// instructions.
fn restoredClientSystemPrompt(
    alloc: Allocator,
    session: *session_adapter.Session,
) error{ OutOfMemory, ClientSystemPromptUnreadable }![]u8 {
    const text = session.clientPrompt(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf(
                "acp",
                "client system prompt unreadable session={s} err={s}",
                .{ session.id(), @errorName(err) },
            );
            return error.ClientSystemPromptUnreadable;
        },
    };
    return text orelse &.{};
}

/// Returns the tool identity record of a restored session
/// (`tool_call_identities.restore`).
fn restoredToolIdentities(
    alloc: Allocator,
    session: *session_adapter.Session,
) Allocator.Error!tool_call_identities.Record {
    return tool_call_identities.restore(alloc, session);
}

/// Opens the session `activation` describes, in its own workspace and with
/// its own credential, and returns it. Every other open session stays open,
/// except where the connection holds one session.
fn activateSession(state: *server.ServerState, activation: SessionActivation) !*server.ActiveSessionState {
    server.closeSessionsBeforeOpen(state);
    const client_system_prompt: []u8 = activation.client_system_prompt orelse &.{};
    const workspace_root = if (activation.workspace) |binding| binding.root else state.launch.root;
    const start = server.loadStartingMode(state, state.alloc, workspace_root);
    var tool_identities = try restoredToolIdentities(state.alloc, activation.v2);
    errdefer tool_identities.deinit(state.alloc);
    const session = try server.openSession(state, .{
        .session_id = activation.session_id,
        .v2 = activation.v2,
        .client_system_prompt = client_system_prompt,
        .tool_identities = tool_identities,
        .model = activation.model,
        .provider = activation.provider,
        .mode = start.id,
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = activation.fast_mode,
        .ultrafast_mode = activation.ultrafast_mode,
        .effort = activation.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = activation.session_rt,
        .mcp_host = activation.mcp_host,
    }, activation.workspace);
    if (activation.credential) |credential| server.adoptSessionCredential(state.alloc, session, credential);
    server.enableSubagentHost(session);
    return session;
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

/// A v2 store's notice that converting a v1 session is slow, sent to the
/// client as the session's agent text, as fx's other notices are.
const ConversionNotice = struct {
    state: *server.Member,
    alloc: Allocator,
    session_id: []const u8,

    fn emit(context: ?*anyopaque, text: []const u8) void {
        const notice: *ConversionNotice = @ptrCast(@alignCast(context.?));
        // Not a saved message of any turn, so it keeps fx's random id, as a
        // live message does.
        var ids: ReplayIds = .{ .turn = null };
        sendAgentHistoryChunk(replayClient(notice.state), notice.alloc, notice.session_id, &ids, text) catch |err|
            debug_trace.logf("acp", "event=conversion_notice_dropped err={s}", .{@errorName(err)});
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
    if (server.sessionsStore(state.host) != null) {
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
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session is busy",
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
        if (server.sessionsStore(state.host)) |store| if (err == error.InvalidSessionFormat) if (store.conversionProblem()) |problem| {
            const message = try alloc.print("Session could not be loaded (InvalidSessionFormat): {s}", .{problem});
            defer alloc.free(message);
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = message });
        };
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session could not be loaded",
        });
    }
    return state.writer.writeError(alloc, msg.id, jsonrpc.sessionNotFound("Session not found", session_id));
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
    const v2_store = server.sessionsStore(state.host) orelse return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    // Watched before the read, so a change saved after the read is hinted.
    if (state.extensions.contains(.list_changes)) {
        const folder = if (params.cwd) |cwd| session_store_paths.normalizeWorkspaceRoot(cwd) else null;
        try state.host.list_watchers.watch(state.host.alloc, state.connection_id, &state.writer, folder);
    }
    return listV2Sessions(state, alloc, msg, v2_store, params);
}

/// `session/status`, in ACP's unstable schema: `open` when this process holds the session in memory,
/// for any connection, and `saved` when only the store holds it, with the state for a client that
/// lists `sh.fx/sessionState`. It changes nothing and doesn't attach this connection to the session.
/// A session fx doesn't know gets `-32002` with its id (`tests/tla/acp/AcpSessionState.tla` StatusTruthful), and a
/// missing or empty id gets `-32602`.
pub fn handleSessionStatus(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, msg.params_raw orelse "null", .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const session_id = sessionId: {
        if (parsed.value != .object) break :sessionId null;
        const value = parsed.value.object.get("sessionId") orelse break :sessionId null;
        // An empty id names no session, so it is missing, as `decideSessionTarget` rules
        // (`tests/tla/acp/AcpSessionTarget.tla`).
        break :sessionId if (value == .string and value.string.len > 0) value.string else null;
    } orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    if (server.openSessionState(state, session_id)) |session_state| {
        if (!state.extensions.contains(.session_state)) return state.writer.writeResponse(alloc, msg.id, "{\"status\":\"open\"}");
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"status\":\"open\",\"_meta\":{\"sh.fx/state\":");
        try writeJsonStr(session_state.jsonString(), &out.writer);
        try out.writer.writeAll("}}");
        return state.writer.writeResponse(alloc, msg.id, out.written());
    }
    if (server.sessionsStore(state.host)) |store| {
        if (store.holds(alloc, session_id)) return state.writer.writeResponse(alloc, msg.id, "{\"status\":\"saved\"}");
    }
    return state.writer.writeError(alloc, msg.id, jsonrpc.sessionNotFound("Session not found", session_id));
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
    var next_cursor_buf: [320]u8 = undefined;
    const next_cursor = if (has_more and summaries.len > 0)
        try std.mem.print(&next_cursor_buf, "v1:{d}:{s}", .{
            summaries[summaries.len - 1].updated_at_ms,
            summaries[summaries.len - 1].id,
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
        // A session this process holds gives its state; one that is only saved gives none.
        if (state.extensions.contains(.session_state)) if (server.openSessionState(state, summary.id)) |session_state| {
            try out.writer.writeAll(",\"_meta\":{\"sh.fx/state\":");
            try writeJsonStr(session_state.jsonString(), &out.writer);
            try out.writer.writeAll("}");
        };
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
            result.continuation = parseListCursor(cursor.string) catch
                return error.InvalidParams;
        }
    }
    return result;
}

fn parseListCursor(raw: []const u8) !session_store.ResumableSessionContinuation {
    if (raw.len == 0 or raw.len > 320) return error.InvalidParams;
    var fields = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidParams, "v1")) {
        return error.InvalidParams;
    }
    const updated_at_ms = std.fmt.parseInt(
        i64,
        fields.next() orelse return error.InvalidParams,
        10,
    ) catch return error.InvalidParams;
    const id = fields.next() orelse return error.InvalidParams;
    if (updated_at_ms < 0 or fields.next() != null) return error.InvalidParams;
    session_store.validateSessionId(id) catch return error.InvalidParams;
    return .{ .updated_at_ms = updated_at_ms, .id = id };
}

/// Replays the session's history to the client. A saved history (v2) is never written
/// by a turn, so it replays without the line lock. An in-memory history changes while a
/// turn runs, so it is read only when no turn holds the slot. The check and the read
/// share one hold of the line lock, which keeps a turn from starting in between. The
/// replay writes to the client under that hold, so a reader that waits for the lock
/// also waits for the replay. Returns false, without replaying, when a turn holds the
/// slot.
fn replayHistoryIfIdle(session: *server.ActiveSessionState, alloc: Allocator, sources: *runtime_tool_presentation.ReplayedSavedOutputSources) !bool {
    // The hold is taken before the line lock, so the list of clients its unlock may send is not
    // written under the line lock (see `session_write_mutex` in server.zig for the order).
    const main = server.holdMain(session);
    defer main.drop();
    if (session.v2 != null) {
        try sendActiveHistoryUpdates(main, session, alloc, sources);
        return true;
    }
    server.lockLine(session);
    defer session.turn.waiting_prompts.unlock();
    if (session.turn.prompt != null) return false;
    try sendActiveHistoryUpdates(main, session, alloc, sources);
    return true;
}

/// The replay client for `member`: its writer and what it takes.
fn replayClient(member: *const server.Member) history_replay.ReplayClient {
    return .{
        .writer = member.writer,
        .extensions = member.extensions,
        .client_compaction = member.client_compaction,
        .steer_input = member.sendsSteerInput(),
    };
}

/// fx acp's facts for a history replay (`history_replay.ReplayView`): the session's saved log or
/// its in-memory turns, its MCP catalog and recorded identities, and the saved-output sources of
/// this replay. The protocol side plans, masks, and writes every frame.
const FxReplayHost = struct {
    /// Owns the entries `sources` records.
    alloc: Allocator,
    workspace_root: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    mcp: ?*mcp_host.Host = null,
    identities: ?*tool_call_identities.Record = null,
    /// Held while an identity is read: the session's turn may record one meanwhile.
    identities_mutex: ?*std.Io.Mutex = null,
    saved: ?*session_adapter.Session = null,
    turns: []const types.HistoryTurn = &.{},
    /// A join's recorded position: the log's record count, or the count of turns in memory. Null
    /// reads every turn.
    position: ?u64 = null,

    fn forSession(
        member: *const server.Member,
        session: *server.ActiveSessionState,
        alloc: Allocator,
        sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    ) FxReplayHost {
        return .{
            .alloc = alloc,
            .workspace_root = session.workspace_root,
            .sources = sources,
            .mcp = sessionHost(member, session),
            .identities = &session.tool_identities,
            .identities_mutex = &session.tool_identities_mutex,
        };
    }

    fn view(self: *FxReplayHost, member: *const server.Member, session_id: []const u8) history_replay.ReplayView {
        return self.viewFor(member_tools.activeToolRegistry(member), replayClient(member), session_id);
    }

    fn viewFor(self: *FxReplayHost, registry: tool_dispatch.Registry, client: history_replay.ReplayClient, session_id: []const u8) history_replay.ReplayView {
        return .{ .context = self, .ops = &fx_replay_ops, .session_id = session_id, .registry = registry, .client = client };
    }

    fn of(ctx: *anyopaque) *FxReplayHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn visitHistory(ctx: *anyopaque, alloc: Allocator, walk: *history_replay.HistoryWalk) anyerror!void {
        const self = of(ctx);
        // Every saved turn, not only those in memory, up to a join's recorded position.
        if (self.saved) |v2| {
            if (self.position) |position| return v2.visitHistoryUpTo(alloc, position, walk);
            return v2.visitHistory(alloc, walk);
        }
        const count = if (self.position) |position| @min(position, self.turns.len) else self.turns.len;
        for (self.turns[0..count], 0..) |turn, index| try walk.appendNumbered(turn, index + 1);
    }

    fn displayTarget(ctx: *anyopaque, arena: Allocator, registry: tool_dispatch.Registry, call: types.ToolCall) anyerror!?[]const u8 {
        return runtime_tool_presentation.readToolResultDisplayTarget(arena, registry, call, of(ctx).sources);
    }

    fn recordSource(ctx: *anyopaque, registry: tool_dispatch.Registry, call: types.ToolCall, result: types.PersistedToolResult) Allocator.Error!void {
        const self = of(ctx);
        return self.sources.record(self.alloc, registry, self.workspace_root, call, result);
    }

    fn mcpIdentity(ctx: *anyopaque, arena: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        const self = of(ctx);
        if (self.identities_mutex) |mutex| mutex.lockUncancelable(io_mod.getIo());
        defer if (self.identities_mutex) |mutex| mutex.unlock(io_mod.getIo());
        if (self.mcp) |h| {
            if (try h.catalog.toolIdentity(arena, name)) |identity| return identity;
        }
        if (self.identities) |record| return record.lookup(arena, name);
        return null;
    }

    fn loadImage(_: *anyopaque, alloc: Allocator, attachment: types.ImageAttachment) anyerror!history_replay.ReplayImage {
        const snapshot = try image_attachments.loadVerifiedSnapshot(alloc, attachment, .{});
        return .{ .media_type = snapshot.media_type, .bytes = snapshot.bytes };
    }
};

const fx_replay_ops: history_replay.ReplayView.Ops = .{
    .visit_history = FxReplayHost.visitHistory,
    .display_target = FxReplayHost.displayTarget,
    .record_source = FxReplayHost.recordSource,
    .mcp_identity = FxReplayHost.mcpIdentity,
    .load_image = FxReplayHost.loadImage,
};

/// fx acp's replay of the saved log `v2` to `client`, from the log alone: no MCP host and no
/// recorded identities. The TUI leader's drift golden (`src/core/app/tui_leader_connection.zig`)
/// replays the same log with the TUI's facts and compares the bytes.
pub fn replaySavedLog(
    alloc: Allocator,
    v2: *session_adapter.Session,
    session_id: []const u8,
    workspace_root: []const u8,
    registry: tool_dispatch.Registry,
    client: history_replay.ReplayClient,
) !void {
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    var replay_host: FxReplayHost = .{ .alloc = alloc, .workspace_root = workspace_root, .sources = &sources, .saved = v2 };
    return history_replay.sendSavedHistory(replay_host.viewFor(registry, client, session_id), alloc);
}

fn sendActiveHistoryUpdates(
    state: *server.Member,
    active: *server.ActiveSessionState,
    alloc: Allocator,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
) !void {
    var replay_host = FxReplayHost.forSession(state, active, alloc, sources);
    replay_host.saved = active.v2;
    replay_host.turns = active.session_rt.agent.history.items;
    return history_replay.sendSavedHistory(replay_host.view(state, active.session_id), alloc);
}

fn sendHistoryTurnAsUpdates(
    state: *server.Member,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    turn: types.HistoryTurn,
    number: ?u64,
) !void {
    var replay_host = FxReplayHost.forSession(state, session, alloc, sources);
    return history_replay.sendHistoryTurn(replay_host.view(state, session.session_id), alloc, turn, number);
}

fn sessionHost(member: *const server.Member, session: *const server.ActiveSessionState) ?*mcp_host.Host {
    if (comptime host_target.is_wasm) return null;
    if (!member.host.cfg.allowsAcpMcp()) return null;
    return session.mcp_host;
}

fn formatPendingInputsNotice(alloc: Allocator, texts: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_adapter.writeUndeliveredPromptPrefix(&out.writer, texts.len);
    try out.writer.writeAll(":");
    for (texts) |text| {
        try out.writer.writeAll("\n\n");
        try out.writer.writeAll(text);
    }
    return out.toOwnedSlice();
}

/// Reports pending accepted prompts on load/resume through `agent_message_chunk`
/// (same channel as `interruptedTurnNotice` and `ConversionNotice`), then marks
/// them withdrawn so they are never sent to the model or re-reported. When the
/// notice cannot be made or sent, or is dropped because the client is gone
/// (`sendAgentHistoryChunkChecked`), the client never saw it, so they stay pending
/// and the next load reports them (`tests/tla/session/AcceptedInput.tla`
/// NoSilentDrop, a2_withdraw_unshown).
fn notifyPendingAcceptedInputs(
    member: *server.Member,
    active: *server.ActiveSessionState,
    alloc: Allocator,
) !void {
    if (comptime !server.has_v2_session_store) return;
    const v2 = active.v2 orelse return;
    const session_id = active.session_id;
    var ids: ReplayIds = .{ .turn = null };
    var reader = v2.pendingInputsReader();
    defer reader.deinit();
    // In-place ACP reloads reuse the open handle after prior withdrawals at higher seqs.
    reader.up_to_seq = null;
    var pending = reader.read(alloc, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=pending_accepted_inputs_read_failed surface=acp err={s}", .{@errorName(err)});
            const notice = try session_adapter.formatPendingRestoreFailedNotice(alloc, err);
            defer alloc.free(notice);
            sendAgentHistoryChunk(replayClient(member), alloc, session_id, &ids, notice) catch |send_err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(send_err)});
            };
            return;
        },
    };
    defer pending.deinit(alloc);
    if (pending.ids.len == 0 and pending.unreadable_ids.len == 0) return;

    var notice_sent = false;
    if (pending.ids.len > 0) {
        if (formatPendingInputsNotice(alloc, pending.texts)) |notice| {
            defer alloc.free(notice);
            if (sendAgentHistoryChunkChecked(replayClient(member), alloc, session_id, &ids, notice)) {
                notice_sent = true;
            } else |err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
            }
        } else |err| {
            debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
        }
        if (!notice_sent) {
            debug_trace.logf("session", "event=pending_inputs_kept surface=acp count={d} reason=notice_not_sent", .{pending.ids.len});
        }
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (notice_sent) {
        v2.recordInputsWithdrawn(pending.ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={s}", .{ pending.ids.len, @errorName(err) });
        };
    }
    if (pending.unreadable_ids.len > 0) {
        v2.recordInputsWithdrawn(pending.unreadable_ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_unreadable_failed surface=acp count={d} err={s}", .{ pending.unreadable_ids.len, @errorName(err) });
        };
    }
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

/// Builds the `session/update` that sends `active`'s title and time, or null
/// when it sends none. The title comes from the saved session, or from the
/// history in memory when `owns_history`: the caller is the session's own
/// turn, or no turn runs. The caller frees the bytes.
fn sessionInfoUpdate(alloc: Allocator, active: *server.ActiveSessionState, owns_history: bool) !?[]u8 {
    const v2_info: ?session_adapter.Session.Info = if (active.v2) |v2| try v2.info(alloc) else null;
    var metadata: session_display_metadata.DisplayMetadata = metadata: {
        if (v2_info) |info| if (info.title) |title| break :metadata .{ .present = true, .title = title };
        // The running turn sends the update when it ends.
        if (!owns_history) return null;
        break :metadata try session_display_metadata.deriveFromHistory(
            alloc,
            active.session_rt.agent.history.items,
        );
    };
    defer metadata.deinit(alloc);
    const updated_at_ms = if (active.wasm_state) |durable|
        durable.updated_at_ms
    else if (v2_info) |info|
        // Not saved yet: a new session has no line before its first prompt.
        if (info.updated_ms > 0) info.updated_ms else io_mod.milliTimestamp()
    else
        io_mod.milliTimestamp();
    const updated_at = (try formatIso8601(alloc, std.math.clamp(updated_at_ms, 0, local_time.max_timestamp_ms))) orelse return error.TimestampOutOfRange;
    defer alloc.free(updated_at);

    return try sessionInfoParams(alloc, active.session_id, metadata.title, updated_at);
}

/// Sends `active`'s title and time to the connection that loads it, `state`,
/// and only to it. `session/load` and `session/resume` use this.
pub fn sendSessionInfoUpdate(state: *server.Member, active: *server.ActiveSessionState, alloc: Allocator, owns_history: bool) !void {
    const json = (try sessionInfoUpdate(alloc, active, owns_history)) orelse return;
    defer alloc.free(json);
    try state.writer.writeNotification(alloc, "session/update", json);
}

/// Sends a running turn's title and time to every audience member, the owner
/// first. Only the turn's own end uses this (prompt.zig). Neither the title nor
/// the time depends on a member's capabilities, so the bytes are built once.
pub fn sendTurnSessionInfoUpdate(active: *server.ActiveSessionState, alloc: Allocator, owns_history: bool) !void {
    const json = (try sessionInfoUpdate(alloc, active, owns_history)) orelse return;
    defer alloc.free(json);
    try sendToAudience(active, alloc, json);
}

/// Builds the usage `session/update` for `active`'s latest completion, against
/// `owner`'s catalog, or null when it reports none. The caller frees the bytes.
fn sessionUsageUpdate(
    alloc: Allocator,
    owner: *server.Member,
    active: *server.ActiveSessionState,
    model: []const u8,
    provider: model_provider.ProviderId,
    providers: provider_set.Set,
) !?[]u8 {
    const used = active.context_used.load(.acquire);
    if (used == 0) return null;
    const provider_bundle = providers.select(provider);
    const capabilities = capabilities: {
        server.lockCatalog(owner.host);
        defer server.unlockCatalog(owner.host);
        break :capabilities owner.host.capability_resolver.available(
            model,
            provider_bundle.fallbackModelCapabilities(model),
        );
    };
    const context_window = capabilities.context_window orelse return null;

    return try usageUpdateParams(alloc, active.session_id, used, context_window);
}

/// The turn's usage update, to every audience member. The turn passes its own
/// model, provider and providers (TurnSettings), so a session/set_config_option
/// during the turn doesn't change which context window the update reports. The
/// owner's catalog builds the bytes, and every member gets the same ones.
pub fn sendTurnSessionUsageUpdate(
    active: *server.ActiveSessionState,
    model: []const u8,
    provider: model_provider.ProviderId,
    providers: provider_set.Set,
    alloc: Allocator,
) !void {
    const main_record = server.holdMain(active);
    defer main_record.drop();
    const json = (try sessionUsageUpdate(alloc, main_record, active, model, provider, providers)) orelse return;
    defer alloc.free(json);
    try sendToAudience(active, alloc, json);
}

/// Writes one `session/update` with `json` to every audience member, the owner first.
fn sendToAudience(active: *server.ActiveSessionState, alloc: Allocator, json: []const u8) !void {
    const audience = server.sessionSink(active).hold();
    defer audience.release();
    try audience.deliver(alloc, "session/update", .none, json, null);
}

const formatIso8601 = fx_messages.formatIso8601;

pub const EffortConfigState = session_join.EffortConfigState;

/// Reasoning-effort selector state for a session, or null when its model
/// advertises no effort options (matching the TUI, which hides
/// the effort picker for those models).
/// Call with the session's `settings_mutex` and `catalog_mutex` held.
pub fn effortConfigState(state: *server.ServerState, active: *const server.ActiveSessionState) ?EffortConfigState {
    const bundle = active.providerSet(state.host).select(active.provider);
    const capabilities = state.host.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (capabilities.reasoning_efforts.len == 0) return null;
    return .{ .efforts = capabilities.reasoning_efforts, .current = active.effort };
}

/// Active-session Fast selector state. Like the CLI's speed picker, the option
/// is exposed only when the active model offers a Fast lane.
/// Call with the session's `settings_mutex` and `catalog_mutex` held.
pub fn fastConfigState(state: *server.ServerState, active: *const server.ActiveSessionState) ?bool {
    const bundle = active.providerSet(state.host).select(active.provider);
    const capabilities = state.host.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!capabilities.supports_fast_mode) return null;
    return active.fast_mode;
}

/// Active-session ultrafast selector state. The option is exposed only where
/// `model_capabilities.ultrafastSupported` allows Ultrafast.
/// Call with the session's `settings_mutex` and `catalog_mutex` held.
pub fn ultrafastConfigState(state: *server.ServerState, active: *const server.ActiveSessionState) ?bool {
    const bundle = active.providerSet(state.host).select(active.provider);
    const capabilities = state.host.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!model_capabilities.ultrafastSupported(capabilities, active.provider, active.model)) return null;
    return active.ultrafast_mode;
}

pub fn effortSupportedBy(efforts: model_capabilities.ReasoningEffortOptions, effort: types.ReasoningEffort) bool {
    if (effort == .auto) return true;
    for (efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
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

// ACP clients take the first option with category `model` as the model
// picker (`tests/tla/acp/AcpConfigCategories.tla` ModelPickerFirst).
test "writeModeConfigOption produces valid json with all modes" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModeConfigOption(&out.writer, test_session_mode_registry, "inspect", true);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"mode\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"inspect\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"review\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"inspect\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"sh.fx/permissionMode\":\"ask\"") != null);
}

test "writeModeConfigOption leaves out sh.fx/permissionMode for a client that doesn't list it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeModeConfigOption(&out.writer, test_session_mode_registry, "inspect", false);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "_meta") == null);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const active = server.firstSession(&state).?;
    _ = server.applySessionMode(state.host.cfg.mode_registry, active, "review");
    const subagents = active.subagent_host.?;
    const children = active.subagent_v2_children.?;
    const parent = active.v2.?;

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

        // The session, its host, its children, and the log they append to are the ones that were there.
        try std.testing.expectEqual(@as(usize, 1), server.sessionCount(&state));
        try std.testing.expect(server.firstSession(&state).? == active);
        try std.testing.expect(active.subagent_host.? == subagents);
        try std.testing.expect(active.subagent_v2_children.? == children);
        try std.testing.expect(active.v2.? == parent);
        // The reused session keeps its mode.
        try std.testing.expectEqualStrings("review", active.mode);
    }

    // A session whose host did not build when it opened gets one on a reload, as it always did.
    server.disableSubagentHost(active);
    try std.testing.expect(active.subagent_host == null);
    try std.testing.expect(active.subagent_v2_children == null);
    var params: std.Io.Writer.Allocating = .init(arena);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &params.writer);
    try params.writer.writeAll(",\"mcpServers\":[]}");
    var again = jsonrpc.Message{
        .id = .{ .integer = 4 },
        .method = "session/load",
        .params_raw = params.writer.buffered(),
    };
    try handleLoadSession(&state, arena, &again);
    const rebuilt = active.subagent_host orelse return error.TestUnexpectedResult;
    try std.testing.expect(active.subagent_v2_children != null);
    try std.testing.expect(active.v2.? == parent);
    // It is wired to the live session: a report a child posts reaches this session's queue.
    try std.testing.expect(rebuilt.report_sink.?.context == @as(?*anyopaque, @ptrCast(active)));
}

test "ACP history excludes typed summaries without filtering original user text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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

test "ACP history replays a saved compaction as one completed update, without its summary, for a client that takes them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
    defer state.deinit();
    state.client_compaction = true;

    try sendTestHistoryTurn(&state, arena, "session-1", .{ .compacted_summary = .{
        .summary = @constCast("internal summary"),
        .removed_turn_count = 4,
        .compaction_count = 3,
    } });
    var file = try tmp.dir.openFile(io_mod.getIo(), "history.jsonl", .{});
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
        var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-resumed-history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    {
        var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
        var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    var replay_host: FxReplayHost = .{ .alloc = arena, .workspace_root = "/workspace", .sources = &sources };
    const frames = try history_replay.planExecutionReplay(
        arena,
        testPlanView(&replay_host),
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

/// A replay view for tests that only plan frames: planning reads the host and the registry, never
/// the client or the session id.
fn testPlanView(replay_host: *FxReplayHost) history_replay.ReplayView {
    return replay_host.viewFor(builtin_tools.registry, undefined, "");
}

/// A session to replay history for in tests that open none.
fn testReplaySession(state: *server.ServerState, session: *server.ActiveSessionState, session_id: []const u8) void {
    session.* = undefined;
    session.client_writer = frame_writer.Writer.initCallback(session, server.forwardToMain);
    session.turn.waiting_prompts = .{};
    server.attachOpenerForTest(session, state) catch unreachable;
    session.session_id = @constCast(session_id);
    session.workspace = &state.launch;
    session.workspace_root = state.launch.root;
    session.tool_identities = .{};
    session.tool_identities_mutex = .init;
    session.mcp_host = null;
}

fn releaseTestReplaySession(state: *server.ServerState, session: *server.ActiveSessionState) void {
    server.dropMembershipForTest(state, session);
    server.freeMembers(session, state.host.alloc);
}

fn sendTestHistoryTurn(state: *server.ServerState, alloc: Allocator, session_id: []const u8, turn: types.HistoryTurn) !void {
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    var session: server.ActiveSessionState = undefined;
    testReplaySession(state, &session, session_id);
    defer releaseTestReplaySession(state, &session);
    return sendHistoryTurnAsUpdates(try server.pendingMember(state), &session, alloc, &sources, turn, null);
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
    var replay_host: FxReplayHost = .{ .alloc = alloc, .workspace_root = "/workspace", .sources = &sources };
    const frames = try history_replay.planExecutionReplay(arena, testPlanView(&replay_host), .{ .tool_steps = steps[0..] });
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqualStrings("Searching zig build test output for \"error:\"", frames[1].tool_call.title);

    // A later turn replayed with the same sources still names the command.
    var later_calls = [_]types.ToolCall{
        .{ .id = "later", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\"}}" },
    };
    var later_steps = [_]types.ToolExecutionStep{.{ .tool_calls = later_calls[0..] }};
    const later = try history_replay.planExecutionReplay(arena, testPlanView(&replay_host), .{ .tool_steps = later_steps[0..] });
    try std.testing.expectEqualStrings("Reading more output from zig build test", later[0].tool_call.title);
}

test "ACP load titles a read with the call from an earlier turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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

    var replay_session: server.ActiveSessionState = undefined;
    testReplaySession(&state, &replay_session, "session-1");
    defer releaseTestReplaySession(&state, &replay_session);
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(arena);
    try sendHistoryTurnAsUpdates(try server.pendingMember(&state), &replay_session, arena, &sources, .{ .assistant = .{
        .user = .{ .text = @constCast("run the tests") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = run_steps[0..] },
    } }, null);
    try sendHistoryTurnAsUpdates(try server.pendingMember(&state), &replay_session, arena, &sources, .{ .assistant = .{
        .user = .{ .text = @constCast("find the failure") },
        .assistant = @constCast("found it"),
        .execution = .{ .tool_steps = read_steps[0..] },
    } }, null);

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "Searching zig build test output for \\\"error:\\\"") != null);
}

test "ACP load maps one-off child denial to invalid params" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
        var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
        try std.testing.expect(server.firstSession(&state) == null);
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
    // (`CapabilityResolver.completeRefresh`).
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

fn initAcpSessionTestState(
    proc: *server.Host,
    alloc: Allocator,
    workspace_root: []const u8,
    capture: std.Io.File,
) !server.ServerState {
    proc.cfg = acpSessionTestConfig();
    const workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(workspace);
    const api_key = try alloc.dupe(u8, "test-key");
    errdefer alloc.free(api_key);
    const selected_model = try alloc.dupe(u8, "test/model");
    errdefer alloc.free(selected_model);
    const configured_model = try alloc.dupe(u8, "test/model");
    errdefer alloc.free(configured_model);

    return .{
        .alloc = alloc,
        .host = proc,
        .writer = .{ .stdout = capture },
        .launch = .{ .root = workspace },
        .api_key = api_key,
        .credential_source = .ai_gateway_api_key,
        .selected_model = selected_model,
        .configured_model = configured_model,
        .agent_step_limit = 8,
        .max_tool_result_bytes = 64 * 1024,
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

    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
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
        state.host.capability_resolver.downFailure(),
    );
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
            var test_host = server.testHost(arena);
            defer test_host.deinit();
            var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
            defer state.deinit();
            state.host.cfg.auth_mode = .host_managed;
            state.credential_source = .host_managed;
            state.host.cfg.minimal_kernel = true;
            state.host.cfg.allow_acp_mcp = false;
            state.host.cfg.home_override = home_path;
            state.configured_ultrafast_mode = baseline;
            state.process_ultrafast_override = process;
            state.ultrafast_mode = process orelse baseline;
            state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
            var msg = jsonrpc.Message{
                .id = .{ .integer = 1 },
                .method = "session/new",
                .params_raw = "{\"mcpServers\":[]}",
            };
            try handleNewSession(&state, arena, &msg);
            const active = server.firstSession(&state).?;
            try std.testing.expectEqual(process orelse baseline, active.ultrafast_mode);
            const v2 = active.v2.?;
            const preferences = try v2.currentPreferences(arena);
            try std.testing.expectEqual(baseline, preferences.ultrafast_mode);
            try v2.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("saved request") },
                .assistant = @constCast("saved answer"),
            } }, types.ConversationLanguage.default());
            const id = try arena.dupe(u8, active.session_id);
            inline for (.{ handleLoadSession, handleResumeSession }) |restore| {
                server.closeSession(&state, server.firstSession(&state).?);
                msg.params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{id});
                try restore(&state, arena, &msg);
                const resumed = server.firstSession(&state).?;
                try std.testing.expectEqual(process orelse baseline, resumed.ultrafast_mode);
                const saved = (try resumed.v2.?.currentPreferences(arena)).ultrafast_mode;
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    state.host.cfg.allow_acp_mcp = false;

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    try std.testing.expect(server.firstSession(&state).?.mcp_host == null);
    const session_id = try alloc.dupe(u8, server.firstSession(&state).?.session_id);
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
        try std.testing.expect(server.firstSession(&state).?.mcp_host == null);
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
        try std.testing.expect(server.firstSession(&state).?.mcp_host == null);
        try std.testing.expectEqualStrings(
            session_id,
            server.firstSession(&state).?.session_id,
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
        var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
        defer state.deinit();
        state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

        var new_msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/new",
            .params_raw = "{\"mcpServers\":[]}",
        };
        try handleNewSession(&state, arena, &new_msg);

        const new_active = server.firstSession(&state).?;
        const new_v2 = new_active.v2.?;
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            new_active.mode,
        );
        _ = server.applySessionMode(
            state.host.cfg.mode_registry,
            new_active,
            "review",
        );
        try std.testing.expectEqualStrings("review", new_active.mode);
        try std.testing.expect(server.firstSession(&state).?.subagent_host != null);

        try new_v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("remember this") },
            .assistant = @constCast("retained answer"),
        } }, .literal("en"));
        const session_id = try alloc.dupe(u8, new_active.session_id);
        defer alloc.free(session_id);
        server.closeSession(&state, server.firstSession(&state).?);
        try std.testing.expect(server.firstSession(&state) == null);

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

        const loaded_active = server.firstSession(&state).?;
        try std.testing.expect(loaded_active.v2 != null);
        try std.testing.expectEqual(@as(usize, 1), loaded_active.session_rt.historyLen());
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            loaded_active.mode,
        );
        try std.testing.expect(server.firstSession(&state).?.subagent_host != null);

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

/// Parks the first of two callers that stop one subagent host at once. A caller that the red code lets
/// stop a host already stopped stays parked, as its stop would use freed memory, so the gate outlives the test.
var two_stoppers_gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{};

// The last holder's end stops a session's subagent host while a client that joined after its look closes
// the session, which stops the same host. Only one caller may stop it: the other must find no host.
test "two callers that stop one session's subagent host at once stop it only once" {
    const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    try std.testing.expect(session.subagent_host != null);

    var takes = std.atomic.Value(usize).init(0);
    prompt_test_controls.subagent_host_takes = &takes;
    defer prompt_test_controls.subagent_host_takes = null;
    prompt_test_controls.subagent_host_gate = &two_stoppers_gate;
    defer prompt_test_controls.subagent_host_gate = null;
    const Stopper = struct {
        fn run(stopped: *server.ActiveSessionState) void {
            server.disableSubagentHost(stopped);
        }
    };
    // The first caller has the host in hand and parks before it stops it.
    const first = try std.Thread.spawn(.{}, Stopper.run, .{session});
    two_stoppers_gate.awaitReached();
    // The second caller comes while the first is inside.
    server.disableSubagentHost(session);
    if (takes.load(.seq_cst) != 1) {
        // Both callers had the host in hand. The parked one would stop freed memory, so it stays parked.
        first.detach();
        return error.TestUnexpectedResult;
    }
    two_stoppers_gate.release();
    first.join();
    try std.testing.expect(session.subagent_host == null);
    server.closeSession(&state, session);
}

/// Parks a session/close that has the session's subagent host in hand. A close that the red code lets
/// hold a host another caller then stops stays parked, as its use would read freed memory, so the gate
/// outlives the test.
var close_in_hand_gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{};

// A client's session/close stops the session's subagent tree while another caller, such as the last
// holder's end after its look, stops the same host. The close must take the host from the session in the
// same hold that stops it, so it never holds a host that the other caller frees.
test "a session/close that stops the subagent host while another caller stops it never holds a host the other took" {
    const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    try std.testing.expect(session.subagent_host != null);

    var taken_in_hand = std.atomic.Value(usize).init(0);
    prompt_test_controls.subagent_host_taken_in_hand = &taken_in_hand;
    defer prompt_test_controls.subagent_host_taken_in_hand = null;
    prompt_test_controls.subagent_host_in_hand_gate = &close_in_hand_gate;
    defer prompt_test_controls.subagent_host_in_hand_gate = null;
    defer prompt_test_controls.subagent_host_in_hand.store(0, .seq_cst);
    const Closer = struct {
        fn run(closed: *server.ActiveSessionState) void {
            server.stopSubagentsForSwitch(closed);
            // A close that stops the host in one hold parks nowhere: it marks the gate as it ends.
            close_in_hand_gate.mark();
        }
    };
    // The close runs until it holds the host outside the lock, or to its end.
    const closer = try std.Thread.spawn(.{}, Closer.run, .{session});
    close_in_hand_gate.awaitReached();
    // The other caller stops the host now.
    server.disableSubagentHost(session);
    if (taken_in_hand.load(.seq_cst) != 0) {
        // The close holds the host the other caller just freed. Its use would read freed memory, so it
        // stays parked.
        closer.detach();
        return error.TestUnexpectedResult;
    }
    close_in_hand_gate.release();
    closer.join();
    try std.testing.expect(session.subagent_host == null);
    server.closeSession(&state, session);
}

// fx acp's end frees a session's subagent host only in the session's close, after the close began, so no
// client that joins after the end looked at the session, and no turn it starts, holds a freed host.
test "fx acp's end stops a session's subagent host only after the session's close began" {
    const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    var state_open = true;
    defer if (state_open) state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&state, arena, &new_msg);
    try std.testing.expect(server.firstSession(&state).?.subagent_host != null);

    var open_stops = std.atomic.Value(usize).init(0);
    var takes = std.atomic.Value(usize).init(0);
    prompt_test_controls.subagent_host_open_stops = &open_stops;
    defer prompt_test_controls.subagent_host_open_stops = null;
    prompt_test_controls.subagent_host_takes = &takes;
    defer prompt_test_controls.subagent_host_takes = null;
    state_open = false;
    state.deinit();
    try std.testing.expectEqual(@as(usize, 1), takes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), open_stops.load(.seq_cst));
}

/// Parks the joiner's reload that holds the host. A reload that the red code lets hold a host the close
/// then stops stays parked, as its use would read freed memory, so the gate outlives the test.
var reload_in_hand_gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{};
var close_decided_gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{};

// The last holder of an empty session decides to close it. A client that joins after that decision and
// before the close takes the session out of the table, and then loads it again, must never hold the
// subagent host that the close stops.
test "a client that joins after the last holder decided to close never holds the subagent host that the close stops" {
    if (comptime !server.follow_supported) return error.SkipZigTest;
    const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();
    var owner_capture = try tmp.dir.createFile(io_mod.getIo(), "owner.jsonl", .{ .read = true });
    defer owner_capture.close(io_mod.getIo());
    var joiner_capture = try tmp.dir.createFile(io_mod.getIo(), "joiner.jsonl", .{ .read = true });
    defer joiner_capture.close(io_mod.getIo());
    var owner = try initAcpSessionTestState(&test_host, arena, workspace_path, owner_capture);
    owner.connection_id = 1;
    defer owner.deinit();
    owner.host.store = try session_adapter.Store.open(owner.host.alloc, home_path, image_snapshots.host);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&owner, arena, &new_msg);
    const session = server.firstSession(&owner).?;
    try std.testing.expect(session.subagent_host != null);
    const load_params = try arena.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ session.session_id, workspace_path });
    var joiner = try initAcpSessionTestState(&test_host, arena, workspace_path, joiner_capture);
    joiner.connection_id = 2;
    defer joiner.deinit();

    var taken_in_hand = std.atomic.Value(usize).init(0);
    prompt_test_controls.subagent_host_taken_in_hand = &taken_in_hand;
    defer prompt_test_controls.subagent_host_taken_in_hand = null;
    prompt_test_controls.subagent_host_in_hand_gate = &reload_in_hand_gate;
    defer prompt_test_controls.subagent_host_in_hand_gate = null;
    defer prompt_test_controls.subagent_host_in_hand.store(0, .seq_cst);
    prompt_test_controls.close_decided_gate = &close_decided_gate;
    defer prompt_test_controls.close_decided_gate = null;

    // The owner's input ends: it is the last member, then the last holder, and it decides to close.
    try std.testing.expect(!server.leaveMember(&owner, session, .left));
    const Holder = struct {
        fn run(holder: *server.ServerState, held: *server.ActiveSessionState) void {
            server.releaseMembershipForSession(holder, held, .left);
        }
    };
    const holder = try std.Thread.spawn(.{}, Holder.run, .{ &owner, session });
    close_decided_gate.awaitReached();

    // A client joins now, and loads the session again.
    const Joiner = struct {
        fn run(state: *server.ServerState, params: []const u8) void {
            // Not the testing allocator: a reload that the red code parks for good keeps this memory.
            var join_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer join_arena.deinit();
            var join_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/load", .params_raw = params };
            handleLoadSession(state, join_arena.allocator(), &join_msg) catch {};
            var reload_msg = jsonrpc.Message{ .id = .{ .integer = 3 }, .method = "session/load", .params_raw = params };
            handleLoadSession(state, join_arena.allocator(), &reload_msg) catch {};
            // A reload that holds no host parks nowhere: it marks the gate as it ends.
            reload_in_hand_gate.mark();
        }
    };
    const loader = try std.Thread.spawn(.{}, Joiner.run, .{ &joiner, load_params });
    reload_in_hand_gate.awaitReached();
    // The close goes on, and stops the host.
    close_decided_gate.release();
    holder.join();
    if (taken_in_hand.load(.seq_cst) != 0) {
        // The reload holds the host the close just freed. Its use would read freed memory, so it stays parked.
        loader.detach();
        return error.TestUnexpectedResult;
    }
    reload_in_hand_gate.release();
    loader.join();
}

test "a switch away from a session drops the reports its host queued and closes its host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    const subagents = session.subagent_host.?;
    // A report and a message the host posted that no prompt took.
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    try subagents.report_sink.?.post(subagents, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "child-1", .text = "found it" } });
    try std.testing.expectEqual(@as(usize, 2), session.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 2), session.report_calls.items.len);

    server.stopSubagentsForSwitch(session);
    try std.testing.expect(session.subagent_host == null);
    try std.testing.expectEqual(@as(usize, 0), session.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), session.report_calls.items.len);
    // The session stays until it closes.
    try std.testing.expectEqual(@as(usize, 1), server.sessionCount(&state));
    // With no host left, a second call has nothing to do.
    server.stopSubagentsForSwitch(session);
    try std.testing.expect(session.subagent_host == null);
    server.closeSession(&state, session);
    try std.testing.expectEqual(@as(usize, 0), server.sessionCount(&state));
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
        try std.json.Stringify.value(.{ .cursor = value }, .{}, &params_out.writer);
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
    const profile_paths = @import("shared").profile_paths;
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    // 101 v2 root sessions: one more than a page holds, so the listing takes two pages.
    const v2_session_count: u64 = 101;
    var id_buf: [32]u8 = undefined;
    var i: u64 = 0;
    while (i < v2_session_count) : (i += 1) {
        const id = try std.mem.print(&id_buf, "list-{d:0>3}", .{i});
        const s = try state.host.store.?.manager.openImport(.{ .id = id, .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    const normal = try state.host.store.?.manager.openImport(.{ .id = "list-normal", .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
    defer normal.release();
    _ = try normal.appendAt(&.{ .turn_started, .turn_committed }, 5000);
    try normal.publishImport();

    const late = try state.host.store.?.manager.openImport(.{ .id = "list-late", .workspace = workspace_path, .host = .ask, .created_ms = 1000 });
    defer late.release();
    _ = try late.appendAt(&.{ .turn_started, .turn_committed }, @as(u64, std.math.maxInt(i64)));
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

test "a reload under another cwd is refused and keeps the queue, and a libfx/new drops what the host it replaces queued" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    const subagents = session.subagent_host.?;
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    // A child's message sits between two reports, and no log of the parent holds it.
    try subagents.report_sink.?.post(subagents, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "child-1", .text = "a note for you" } });
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-3", .work_id = "work-3", .call_id = "call-3", .outcome = .completed, .output = "done" } });
    try std.testing.expectEqual(@as(usize, 3), session.worker.queuedPromptCount());

    // A load of the open session under another cwd is refused and changes nothing: the
    // session keeps its host, its queue, and the calls the queue answers.
    try tmp.dir.createDirPath(io_mod.getIo(), "other");
    const other_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "other");
    defer alloc.free(other_path);
    var reload_params: std.Io.Writer.Allocating = .init(arena);
    defer reload_params.deinit();
    try reload_params.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session.session_id, &reload_params.writer);
    try reload_params.writer.writeAll(",\"cwd\":");
    try writeJsonStr(other_path, &reload_params.writer);
    try reload_params.writer.writeAll(",\"mcpServers\":[]}");
    var reload_msg = jsonrpc.Message{
        .id = .{ .integer = 3 },
        .method = "session/load",
        .params_raw = reload_params.writer.buffered(),
    };
    try handleLoadSession(&state, arena, &reload_msg);
    try std.testing.expectEqual(@as(usize, 1), server.sessionCount(&state));
    try std.testing.expect(server.firstSession(&state).? == session);
    try std.testing.expect(session.subagent_host.? == subagents);
    try std.testing.expectEqual(@as(usize, 3), session.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 3), session.report_calls.items.len);
    try capture.sync(io_mod.getIo());
    {
        var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-output.jsonl", .{});
        defer captured_file.close(io_mod.getIo());
        const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
        defer alloc.free(captured);
        try std.testing.expect(std.mem.find(u8, captured, "Session is open in another workspace") != null);
    }

    // Where the connection holds one session, as the libfx kernel does, a libfx/new session
    // replaces a session whose host queued reports, and drops all the mail, a message too.
    state.host.cfg.minimal_kernel = true;
    var libfx_msg = jsonrpc.Message{
        .id = .{ .integer = 4 },
        .method = "libfx/new",
        .params_raw = "{}",
    };
    try handleNewLibfxSession(&state, arena, &libfx_msg);
    try std.testing.expectEqual(@as(usize, 1), server.sessionCount(&state));
    const next = server.firstSession(&state).?;
    try std.testing.expectEqual(@as(usize, 0), next.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), next.report_calls.items.len);
    try std.testing.expect(next.subagent_host == null);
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

/// A connection's frames in the order it wrote them, for the join tests.
const JoinFrames = struct {
    alloc: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *JoinFrames = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(self.alloc, frame);
    }

    fn deinit(self: *JoinFrames) void {
        self.bytes.deinit(self.alloc);
    }
};

/// A connection of the join tests: its writer keeps its frames, and it shares `shared`.
fn joinTestState(alloc: Allocator, proc: *server.Host, frames: *JoinFrames, root: []const u8) !server.ServerState {
    proc.cfg = acpSessionTestConfig();
    return .{
        .alloc = alloc,
        .host = proc,
        .writer = frame_writer.Writer.initCallback(frames, JoinFrames.write),
        .launch = .{ .root = try alloc.dupe(u8, root) },
    };
}

/// Opens the owner's session `session_joined`, with no history and no turn.
fn openJoinSession(owner: *server.ServerState) !*server.ActiveSessionState {
    return openJoinSessionNamed(owner, "session_joined");
}

/// Opens the owner's session `id`, with no history and no turn.
fn openJoinSessionNamed(owner: *server.ServerState, id: []const u8) !*server.ActiveSessionState {
    const session_id = try owner.alloc.dupe(u8, id);
    const model = try owner.alloc.dupe(u8, "test/model");
    return server.openSession(owner, .{
        .session_id = session_id,
        .model = model,
        .mode = test_session_mode_registry.default_mode_id,
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 8,
        .max_tool_result_bytes = 64 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 100 },
    }, null);
}

/// Saves one turn to the owner's history, as a finished turn does.
fn commitJoinTestTurn(alloc: Allocator, session: *server.ActiveSessionState, question: []const u8, answer: []const u8) !void {
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast(question) },
        .assistant = @constCast(answer),
    } };
    const prepared = try session.session_rt.prepareHistoryEntry(alloc, turn);
    session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
}

/// The owner's turn sends one agent thought, as its audience sees it.
fn deliverOwnerThought(alloc: Allocator, session: *server.ActiveSessionState, text: []const u8) !void {
    const params = try alloc.print(
        "{{\"sessionId\":\"session_joined\",\"update\":{{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}}}}}}",
        .{text},
    );
    defer alloc.free(params);
    var audience = server.lockAudience(session);
    defer audience.unlock();
    try audience.deliver(alloc, "session/update", .none, params, null);
}

/// Asserts that `needle` occurs `expected` times in `bytes`.
fn expectOccurrences(bytes: []const u8, needle: []const u8, expected: usize) !void {
    var seen: usize = 0;
    var rest = bytes;
    while (std.mem.find(u8, rest, needle)) |at| {
        seen += 1;
        rest = rest[at + needle.len ..];
    }
    try std.testing.expectEqual(expected, seen);
}

test "a second connection of the process follows a loaded session: the saved turns, the running copy, the answer, then live updates" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    try commitJoinTestTurn(alloc, session, "question one", "answer one");
    try deliverOwnerThought(alloc, session, "thought before join");

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"cwd\":\"/elsewhere\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);

    // The saved turn, then the copy's thought, then the answer with the owner's folder.
    const history_at = std.mem.find(u8, joiner_frames.bytes.items, "question one") orelse return error.TestExpectedEqual;
    const thought_at = std.mem.find(u8, joiner_frames.bytes.items, "thought before join") orelse return error.TestExpectedEqual;
    const answer_at = std.mem.find(u8, joiner_frames.bytes.items, "\"sh.fx/cwd\":\"/tmp/workspace\"") orelse return error.TestExpectedEqual;
    try std.testing.expect(history_at < thought_at and thought_at < answer_at);

    // A live update after the join reaches both connections once, and the joiner gets it after the answer.
    try deliverOwnerThought(alloc, session, "after join");
    try expectOccurrences(owner_frames.bytes.items, "after join", 1);
    try expectOccurrences(joiner_frames.bytes.items, "after join", 1);
    try expectOccurrences(joiner_frames.bytes.items, "thought before join", 1);
    try expectOccurrences(owner_frames.bytes.items, "thought before join", 1);
    const live_at = std.mem.find(u8, joiner_frames.bytes.items, "after join") orelse return error.TestExpectedEqual;
    try std.testing.expect(live_at > answer_at);
}

test "a joiner's first clients list names both clients, comes before its load answer, and marks the owner main" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    owner.extensions = .initMany(&.{.session_clients});
    defer owner.deinit();
    _ = try openJoinSession(&owner);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    joiner.extensions = .initMany(&.{.session_clients});
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"cwd\":\"/elsewhere\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);

    const list_at = std.mem.find(u8, joiner_frames.bytes.items, "_sh.fx/session/clients_update") orelse return error.TestExpectedEqual;
    const answer_at = std.mem.find(u8, joiner_frames.bytes.items, "\"sh.fx/cwd\"") orelse return error.TestExpectedEqual;
    try std.testing.expect(list_at < answer_at);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "\"clients\":[{\"clientId\":\"c1\",\"main\":true},{\"clientId\":\"c2\",\"main\":false}]") != null);
}

test "a load of a session whose last client closed it gets -32002 with a load-again message and joins nothing" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    // The owner, the last member, closes the session: its close is decided before it starts.
    try std.testing.expect(!server.leaveMember(&owner, session, .closed));

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"cwd\":\"/elsewhere\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "\"code\":-32002") != null);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "Session is closing; load it again") != null);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "\"sessionId\":\"session_joined\"") != null);
    try std.testing.expectEqual(@as(usize, 0), joiner.memberships.items.len);
    server.closeSession(&owner, session);
}

test "a resume joins a session another connection has open, with no replay" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    try commitJoinTestTurn(alloc, session, "question one", "answer one");
    try deliverOwnerThought(alloc, session, "thought before join");

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var resume_msg = jsonrpc.Message{
        .id = .{ .integer = 3 },
        .method = "session/resume",
        .params_raw = "{\"sessionId\":\"session_joined\"}",
    };
    try handleResumeSession(&joiner, alloc, &resume_msg);

    // No replay: neither the saved turn nor the copy is sent, only the answer.
    try expectOccurrences(joiner_frames.bytes.items, "question one", 0);
    try expectOccurrences(joiner_frames.bytes.items, "thought before join", 0);
    try expectOccurrences(joiner_frames.bytes.items, "\"sh.fx/cwd\":\"/tmp/workspace\"", 1);

    try deliverOwnerThought(alloc, session, "after resume");
    try expectOccurrences(joiner_frames.bytes.items, "after resume", 1);
    try expectOccurrences(owner_frames.bytes.items, "after resume", 1);
}

test "a follower's session/close detaches it, the session stays open for its owner, and later updates reach only the owner" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    try std.testing.expectEqual(@as(usize, 1), server.followerCountForTest(session));

    var close_msg = jsonrpc.Message{
        .id = .{ .integer = 4 },
        .method = "session/close",
        .params_raw = "{\"sessionId\":\"session_joined\"}",
    };
    try server.handleCloseSession(&joiner, alloc, &close_msg);
    try std.testing.expectEqual(@as(usize, 0), server.followerCountForTest(session));
    try std.testing.expectEqual(@as(usize, 0), server.followingCountForTest(&joiner));

    // The owner's session is still open, and the owner gets the next update alone.
    try std.testing.expect(server.findSession(&owner, "session_joined") != null);
    try deliverOwnerThought(alloc, session, "after close");
    try expectOccurrences(owner_frames.bytes.items, "after close", 1);
    try expectOccurrences(joiner_frames.bytes.items, "after close", 0);
}

test "a follower connection that ends detaches from the session it followed" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    try std.testing.expectEqual(@as(usize, 1), server.followerCountForTest(session));

    // The connection ends: its deinit leaves the session before anything it owns is freed.
    joiner.deinit();
    try std.testing.expectEqual(@as(usize, 0), server.followerCountForTest(session));

    try deliverOwnerThought(alloc, session, "after end");
    try expectOccurrences(owner_frames.bytes.items, "after end", 1);
    try expectOccurrences(joiner_frames.bytes.items, "after end", 0);
}

/// A connection whose writer the test chooses, for the tests that need more than a capture.
fn joinTestStateOn(alloc: Allocator, proc: *server.Host, writer: frame_writer.Writer, root: []const u8) !server.ServerState {
    proc.cfg = acpSessionTestConfig();
    return .{
        .alloc = alloc,
        .host = proc,
        .writer = writer,
        .launch = .{ .root = try alloc.dupe(u8, root) },
    };
}

/// A joiner's writer that holds its first frame until the test releases it, as a client that stops
/// reading holds a join's write once its connection's queue is full.
const ParkedJoinWriter = struct {
    gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{},

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        _ = frame;
        const self: *ParkedJoinWriter = @ptrCast(@alignCast(raw.?));
        self.gate.parkFirst();
    }
};

/// How long the test waits for a request on another session while a join is held.
const other_session_wait_ms: u64 = 5_000;

// A join whose write waits for its client holds no lock the whole process shares, so a follower's
// request on another session of the same fx acp goes on while it waits.
test "a joiner whose write waits on one session does not hold up a follower's request on another session" {
    if (comptime !server.follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    _ = try openJoinSessionNamed(&owner, "session_slow");
    _ = try openJoinSessionNamed(&owner, "session_other");

    var other_frames = JoinFrames{ .alloc = alloc };
    defer other_frames.deinit();
    var other = try joinTestState(alloc, &test_host, &other_frames, "/tmp/elsewhere");
    other.connection_id = 3;
    other.initialized = true;
    defer other.deinit();
    var load_other = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/load", .params_raw = "{\"sessionId\":\"session_other\",\"mcpServers\":[]}" };
    try handleLoadSession(&other, alloc, &load_other);

    var parked: ParkedJoinWriter = .{};
    var slow = try joinTestStateOn(alloc, &test_host, frame_writer.Writer.initCallback(&parked, ParkedJoinWriter.write), "/tmp/elsewhere");
    slow.connection_id = 2;
    defer slow.deinit();
    const SlowJoin = struct {
        fn run(state: *server.ServerState) void {
            var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/load", .params_raw = "{\"sessionId\":\"session_slow\",\"mcpServers\":[]}" };
            // The join ends after the release; the test checks only what ran while it waited.
            handleLoadSession(state, std.testing.allocator, &msg) catch {};
        }
    };
    const slow_join = try std.Thread.spawn(.{}, SlowJoin.run, .{&slow});
    parked.gate.awaitReached();

    // A follower's cancel request takes the session from the process's table as its prompt does
    // (`SharedSessions.retain`), and asks no model.
    var answered = std.atomic.Value(bool).init(false);
    const OtherRequest = struct {
        fn run(state: *server.ServerState, done: *std.atomic.Value(bool)) void {
            var msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/cancel", .params_raw = "{\"sessionId\":\"session_other\"}" };
            // A failed answer leaves it out of the frames, which the test reports.
            server.dispatch(state, std.testing.allocator, &msg) catch {};
            done.store(true, .release);
        }
    };
    const request = try std.Thread.spawn(.{}, OtherRequest.run, .{ &other, &answered });
    var waited: u64 = 0;
    while (!answered.load(.acquire) and waited < other_session_wait_ms) : (waited += 1) io_mod.sleep(std.time.ns_per_ms);
    const answered_while_held = answered.load(.acquire);
    parked.gate.release();
    request.join();
    slow_join.join();
    if (!answered_while_held) return error.RequestWaitedForTheOtherSessionsJoin;
    try std.testing.expect(std.mem.find(u8, other_frames.bytes.items, "\"id\":2,\"result\":null") != null);
}

/// A drain sink that holds each frame until the test releases it, as a client that reads too
/// slowly holds a joiner's queue full.
const HeldSink = struct {
    gate: @import("../protocol/libfx/prompt_test_controls.zig").Gate = .{},

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        _ = frame;
        const self: *HeldSink = @ptrCast(@alignCast(raw.?));
        self.gate.park();
    }

    fn end(_: ?*anyopaque) void {}

    fn sink(self: *HeldSink) frame_writer.Outbox.Sink {
        return .{ .context = self, .write = write, .end = end };
    }
};

/// How long a close may wait for a joiner that is still in its walk. The close cuts that
/// joiner's stream in its first hold, so the walk's next write fails at once, and a write that
/// waits for room in its queue is woken; a write already on the wire ends within the leader's
/// per-frame cut (`max_write_wait_ms` in leader.zig, 1000 ms).
const close_join_wait_bound_ms: u64 = 1_000;

// A client that reads slowly keeps a join's walk going for as long as it likes. The owner's
// close must not wait for it: it ends that joiner as a cut does, and goes on.
test "a close ends a joiner that is still in its walk, and waits no longer than the cut bound" {
    if (comptime !server.follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSessionNamed(&owner, "session_closing_walk");
    // Three saved turns: the walk writes more frames than the joiner's queue takes.
    try commitJoinTestTurn(alloc, session, "question one", "answer one");
    try commitJoinTestTurn(alloc, session, "question two", "answer two");
    try commitJoinTestTurn(alloc, session, "question three", "answer three");

    var held: HeldSink = .{};
    var outbox = frame_writer.Outbox.init(alloc, 1);
    defer outbox.deinit();
    const drain = try std.Thread.spawn(.{}, frame_writer.Outbox.drain, .{ &outbox, held.sink() });
    var joiner = try joinTestStateOn(alloc, &test_host, frame_writer.Writer.initQueued(&outbox), "/tmp/elsewhere");
    joiner.connection_id = 2;
    const Join = struct {
        fn run(state: *server.ServerState) void {
            var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/load", .params_raw = "{\"sessionId\":\"session_closing_walk\",\"mcpServers\":[]}" };
            // A cut walk fails here; the test checks the close, not this join's result.
            handleLoadSession(state, std.testing.allocator, &msg) catch {};
        }
    };
    const join_thread = try std.Thread.spawn(.{}, Join.run, .{&joiner});
    // The drain holds the first frame, and the walk waits for room for a later one.
    held.gate.awaitReached();
    var waited: u64 = 0;
    while (waited < close_join_wait_bound_ms) : (waited += 1) {
        outbox.mutex.lockUncancelable(io_mod.getIo());
        const queued = outbox.bytes > 0;
        outbox.mutex.unlock(io_mod.getIo());
        if (queued) break;
        io_mod.sleep(std.time.ns_per_ms);
    }

    var closed = std.atomic.Value(bool).init(false);
    const Close = struct {
        fn run(state: *server.ServerState, open: *server.ActiveSessionState, done: *std.atomic.Value(bool)) void {
            server.closeSession(state, open);
            done.store(true, .release);
        }
    };
    const started = io_mod.milliTimestamp();
    const close_thread = try std.Thread.spawn(.{}, Close.run, .{ &owner, session, &closed });
    waited = 0;
    while (!closed.load(.acquire) and waited < close_join_wait_bound_ms) : (waited += 1) io_mod.sleep(std.time.ns_per_ms);
    const closed_in_bound = closed.load(.acquire);
    const close_ms = io_mod.milliTimestamp() - started;
    held.gate.release();
    close_thread.join();
    join_thread.join();
    joiner.deinit();
    outbox.stop(0);
    drain.join();
    if (!closed_in_bound) {
        std.debug.print("the close waited {d} ms for the joiner's walk\n", .{close_ms});
        return error.CloseWaitedForTheJoinersWalk;
    }
}

/// The number of times `needle` occurs in `bytes`.
fn countOccurrences(bytes: []const u8, needle: []const u8) usize {
    var seen: usize = 0;
    var rest = bytes;
    while (std.mem.find(u8, rest, needle)) |at| {
        seen += 1;
        rest = rest[at + needle.len ..];
    }
    return seen;
}

/// Sends an owner update from another thread as the joiner's answer is written.
/// The join holds the session's audience lock while it writes the answer, so the
/// thread waits until the joiner is listed, and the update then follows the answer.
const SendOnAnswer = struct {
    alloc: Allocator,
    frames: *JoinFrames,
    session: *server.ActiveSessionState,
    thread: ?std.Thread = null,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *SendOnAnswer = @ptrCast(@alignCast(raw.?));
        try self.frames.bytes.appendSlice(self.frames.alloc, frame);
        if (self.thread == null and std.mem.find(u8, frame, "sh.fx/cwd") != null) {
            self.thread = try std.Thread.spawn(.{}, sendOwnerThought, .{ self.alloc, self.session });
        }
    }

    fn sendOwnerThought(alloc: Allocator, session: *server.ActiveSessionState) void {
        // A failed send leaves the update out of the joiner's frames, which the test reports.
        deliverOwnerThought(alloc, session, "right after the join") catch {};
    }
};

test "a joiner of a running turn whose copy dropped part of its output gets the kept start, the notice, then the answer" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);

    // The copy keeps the first update. The second is larger than the copy's limit, so it is dropped, and so is every update after it.
    try deliverOwnerThought(alloc, session, "kept start");
    const prefix = "{\"sessionId\":\"session_joined\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"";
    const suffix = "\"}}}";
    const body_len = server.RunningCopy.limit_bytes + 1;
    const oversized = try alloc.alloc(u8, prefix.len + body_len + suffix.len);
    defer alloc.free(oversized);
    @memcpy(oversized[0..prefix.len], prefix);
    @memset(oversized[prefix.len..][0..body_len], 'x');
    @memcpy(oversized[prefix.len + body_len ..], suffix);
    {
        var audience = server.lockAudience(session);
        defer audience.unlock();
        try audience.deliver(alloc, "session/update", .none, oversized, null);
    }
    try deliverOwnerThought(alloc, session, "after the drop");
    try std.testing.expectEqual(@as(usize, 1), session.turn.running_copy.entries.items.len);
    try std.testing.expect(session.turn.running_copy.dropped > 0);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);

    const kept_at = std.mem.find(u8, joiner_frames.bytes.items, "kept start") orelse return error.TestExpectedEqual;
    const notice_at = std.mem.find(u8, joiner_frames.bytes.items, "fx kept only the start of this turn's output, so part of it isn't shown.") orelse return error.TestExpectedEqual;
    const answer_at = std.mem.find(u8, joiner_frames.bytes.items, "\"sh.fx/cwd\"") orelse return error.TestExpectedEqual;
    try std.testing.expect(kept_at < notice_at and notice_at < answer_at);
    try expectOccurrences(joiner_frames.bytes.items, "fx kept only the start of this turn's output, so part of it isn't shown.", 1);
    try expectOccurrences(joiner_frames.bytes.items, "after the drop", 0);
    try expectOccurrences(owner_frames.bytes.items, "after the drop", 1);
}

test "a joiner's answer comes before an owner update sent right after the join" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    try commitJoinTestTurn(alloc, session, "question one", "answer one");

    var send = SendOnAnswer{ .alloc = alloc, .frames = &joiner_frames, .session = session };
    var joiner = try joinTestStateOn(alloc, &test_host, frame_writer.Writer.initCallback(&send, SendOnAnswer.write), "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    // Declared after the joiner, so the thread finishes before the joiner is freed.
    defer if (send.thread) |thread| thread.join();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    if (send.thread) |thread| {
        thread.join();
        send.thread = null;
    }

    const answer_at = std.mem.find(u8, joiner_frames.bytes.items, "\"sh.fx/cwd\"") orelse return error.TestExpectedEqual;
    const update_at = std.mem.find(u8, joiner_frames.bytes.items, "right after the join") orelse return error.TestExpectedEqual;
    try std.testing.expect(answer_at < update_at);
    try expectOccurrences(joiner_frames.bytes.items, "right after the join", 1);
    try expectOccurrences(owner_frames.bytes.items, "right after the join", 1);
}

/// The bytes of a joiner's frames, with the session id as `<sid>` and each random id as `<id>`.
fn joinStreamForTest(alloc: Allocator, bytes: []const u8) ![]u8 {
    const named = try std.mem.replaceOwned(u8, alloc, bytes, "session_joined", "<sid>");
    defer alloc.free(named);
    return hideRandomIdsForTest(alloc, named);
}

/// A joiner's frames on `session/load` of the pinned session: a saved turn, a prompt that starts a
/// turn, a kept thought, an oversized thought that the copy drops, and one more thought after the
/// drop. A rich joiner lists `sh.fx/sessionClients` with `sh.fx/promptDelivery`, and shows notices
/// and compactions; a plain one does none of those.
fn pinnedJoinStream(alloc: Allocator, rich: bool) ![]u8 {
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    owner.extensions = .initMany(&.{.session_clients});
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    try commitJoinTestTurn(alloc, session, "question one", "answer one");
    try server.announcePromptTurn(session, owner.connection_id, alloc, "joined-prompt", "JOINED_PROMPT", &.{});
    try deliverOwnerThought(alloc, session, "kept start");

    const prefix = "{\"sessionId\":\"session_joined\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"";
    const suffix = "\"}}}";
    const body_len = server.RunningCopy.limit_bytes + 1;
    const oversized = try alloc.alloc(u8, prefix.len + body_len + suffix.len);
    defer alloc.free(oversized);
    @memcpy(oversized[0..prefix.len], prefix);
    @memset(oversized[prefix.len..][0..body_len], 'x');
    @memcpy(oversized[prefix.len + body_len ..], suffix);
    {
        var audience = server.lockAudience(session);
        defer audience.unlock();
        try audience.deliver(alloc, "session/update", .none, oversized, null);
    }
    try deliverOwnerThought(alloc, session, "after the drop");

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    defer joiner.deinit();
    joiner.connection_id = 2;
    if (rich) {
        joiner.extensions = .initMany(&.{ .session_clients, .prompt_delivery });
        joiner.client_notices = true;
        joiner.client_compaction = true;
    }
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"cwd\":\"/elsewhere\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    return joinStreamForTest(alloc, joiner_frames.bytes.items);
}

// P1 and P2 pin the joiner's whole load stream and its answer. P4 pins the clients list. Each
// expected string is what `pinnedJoinStream` sends, reviewed by hand.

test "pin: a joiner's load stream has these exact bytes for a rich client" {
    const alloc = std.testing.allocator;
    const actual = try pinnedJoinStream(alloc, true);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"question one"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"answer one"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"joined-prompt","content":{"type":"text","text":"JOINED_PROMPT"},"_meta":{"sh.fx/client":"c1"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"kept start"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"notice","severity":"info","title":"fx kept only the start of this turn's output, so part of it isn't shown."}}}
        \\{"jsonrpc":"2.0","method":"_sh.fx/session/clients_update","params":{"sessionId":"<sid>","clients":[{"clientId":"c1","main":true},{"clientId":"c2","main":false}]}}
        \\{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]},"_meta":{"sh.fx/cwd":"/tmp/workspace"}}}
        \\
    , actual);
}

test "pin: a joiner's load stream has these exact bytes for a plain client" {
    const alloc = std.testing.allocator;
    const actual = try pinnedJoinStream(alloc, false);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"question one"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"answer one"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"joined-prompt","content":{"type":"text","text":"JOINED_PROMPT"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"kept start"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"fx kept only the start of this turn's output, so part of it isn't shown."}}}}
        \\{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]},"_meta":{"sh.fx/cwd":"/tmp/workspace"}}}
        \\
    , actual);
}

test "pin: a joiner's session/load answer has these exact bytes" {
    const alloc = std.testing.allocator;
    const actual = try pinnedJoinStream(alloc, true);
    defer alloc.free(actual);
    const marker = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":";
    const start = std.mem.find(u8, actual, marker) orelse return error.TestExpectedEqual;
    const end = (std.mem.findScalarPos(u8, actual, start, '\n') orelse return error.TestExpectedEqual) + 1;
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]},"_meta":{"sh.fx/cwd":"/tmp/workspace"}}}
        \\
    , actual[start..end]);
}

test "pin: a joiner's clients list has these exact bytes" {
    const alloc = std.testing.allocator;
    const actual = try pinnedJoinStream(alloc, true);
    defer alloc.free(actual);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    var rest = actual;
    while (std.mem.findScalar(u8, rest, '\n')) |end| {
        const line = rest[0..end];
        if (std.mem.find(u8, line, "_sh.fx/session/clients_update") != null) {
            try lines.appendSlice(alloc, line);
            try lines.append(alloc, '\n');
        }
        rest = rest[end + 1 ..];
    }
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"_sh.fx/session/clients_update","params":{"sessionId":"<sid>","clients":[{"clientId":"c1","main":true},{"clientId":"c2","main":false}]}}
        \\
    , lines.items);
}

/// A joiner's frames on `session/load` after the owner's steer, which sits in the running copy:
/// a plain client, or a listing one with `sh.fx/promptDelivery`.
fn steerReplayStream(alloc: Allocator, listing: bool) ![]u8 {
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    owner.extensions = .initMany(&.{.session_clients});
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    {
        var audience = server.lockAudience(session);
        defer audience.unlock();
        _ = try server.deliverUserChunk(&audience, alloc, "session_joined", .{
            .sender = owner.connection_id,
            .message_id = "steer-1",
            .content = .{ .steer = .{ .text = "STEER_COPY", .request_id = null, .input_id = "input-1" } },
        });
    }

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    defer joiner.deinit();
    joiner.connection_id = 2;
    if (listing) {
        joiner.extensions = .initMany(&.{ .session_clients, .prompt_delivery });
        joiner.client_notices = true;
    }
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"cwd\":\"/elsewhere\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    return joinStreamForTest(alloc, joiner_frames.bytes.items);
}

test "pin: a plain joiner's replay of a steer in the running copy has these exact bytes" {
    const alloc = std.testing.allocator;
    const actual = try steerReplayStream(alloc, false);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"steer-1","content":{"type":"text","text":"STEER_COPY"}}}}
        \\{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]},"_meta":{"sh.fx/cwd":"/tmp/workspace"}}}
        \\
    , actual);
}

test "pin: a listing joiner's replay of a steer in the running copy has these exact bytes" {
    const alloc = std.testing.allocator;
    const actual = try steerReplayStream(alloc, true);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"steer-1","content":{"type":"text","text":"STEER_COPY"},"_meta":{"sh.fx/steerInput":{"requestId":null,"inputId":"input-1"},"sh.fx/client":"c1"}}}}
        \\{"jsonrpc":"2.0","method":"_sh.fx/session/clients_update","params":{"sessionId":"<sid>","clients":[{"clientId":"c1","main":true},{"clientId":"c2","main":false}]}}
        \\{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]},"_meta":{"sh.fx/cwd":"/tmp/workspace"}}}
        \\
    , actual);
}

test "a repeat session/load of a followed session replays again and adds no second follower" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);
    try commitJoinTestTurn(alloc, session, "question one", "answer one");
    try deliverOwnerThought(alloc, session, "thought before join");

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    const once = countOccurrences(joiner_frames.bytes.items, "question one");
    try std.testing.expect(once > 0);

    var repeat_msg = jsonrpc.Message{
        .id = .{ .integer = 3 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &repeat_msg);

    try std.testing.expectEqual(@as(usize, 1), server.followerCountForTest(session));
    try std.testing.expectEqual(@as(usize, 1), server.followingCountForTest(&joiner));
    try expectOccurrences(joiner_frames.bytes.items, "question one", 2 * once);
    try expectOccurrences(joiner_frames.bytes.items, "thought before join", 2);
    try expectOccurrences(joiner_frames.bytes.items, "\"sh.fx/cwd\"", 2);

    try deliverOwnerThought(alloc, session, "after repeat");
    try expectOccurrences(joiner_frames.bytes.items, "after repeat", 1);
    try expectOccurrences(owner_frames.bytes.items, "after repeat", 1);
}

test "a follower's set_mode and set_config_option get -32600, and the owner's session is unchanged" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    owner.connection_id = 1;
    defer owner.deinit();
    const session = try openJoinSession(&owner);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    joiner.connection_id = 2;
    defer joiner.deinit();
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    joiner.initialized = true;

    const mode_before = session.mode;
    const owner_bytes_before = owner_frames.bytes.items.len;
    const joiner_bytes_before = joiner_frames.bytes.items.len;

    // A joined client's prompt is accepted, so it is not sent here. Its cancel is answered, not refused.
    var mode_msg = jsonrpc.Message{
        .id = .{ .integer = 11 },
        .method = "session/set_mode",
        .params_raw = "{\"sessionId\":\"session_joined\",\"modeId\":\"plan\"}",
    };
    try server.dispatch(&joiner, alloc, &mode_msg);
    var cancel_msg = jsonrpc.Message{
        .id = .{ .integer = 12 },
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_joined\"}",
    };
    try server.dispatch(&joiner, alloc, &cancel_msg);
    var config_msg = jsonrpc.Message{
        .id = .{ .integer = 13 },
        .method = "session/set_config_option",
        .params_raw = "{\"sessionId\":\"session_joined\",\"configId\":\"model\",\"value\":\"test/other\"}",
    };
    try server.dispatch(&joiner, alloc, &config_msg);

    const refused = joiner_frames.bytes.items[joiner_bytes_before..];
    try expectOccurrences(refused, "\"code\":-32600", 2);
    try expectOccurrences(refused, "This session is open on another connection; only that connection can change it.", 2);
    try std.testing.expect(std.mem.find(u8, refused, "\"id\":12,\"result\":null") != null);
    try std.testing.expectEqual(owner_bytes_before, owner_frames.bytes.items.len);
    try std.testing.expectEqualStrings(mode_before, session.mode);
    try std.testing.expect(session.turn.prompt == null);
    try std.testing.expectEqual(@as(usize, 1), server.followerCountForTest(session));
}

test "a client that joins while a prompt's turn runs gets the prompt once, in the replay" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    defer owner.deinit();
    owner.connection_id = 1;
    const session = try openJoinSession(&owner);

    // The owner's prompt starts its turn before anyone joins. Its client gets no copy.
    try server.announcePromptTurn(session, owner.connection_id, alloc, "joined-prompt", "JOINED_PROMPT", &.{});
    try expectOccurrences(owner_frames.bytes.items, "JOINED_PROMPT", 0);

    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    defer joiner.deinit();
    joiner.connection_id = 2;
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[]}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);
    joiner.initialized = true;
    try expectOccurrences(joiner_frames.bytes.items, "JOINED_PROMPT", 1);
    try expectOccurrences(joiner_frames.bytes.items, "user_message_chunk", 1);
}

/// `session/new` params that send `text` as the client's system prompt.
fn newParamsWithPrompt(alloc: Allocator, text: []const u8) ![]u8 {
    return alloc.print("{{\"mcpServers\":[],\"systemPrompt\":{{\"mode\":\"append\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{text});
}

/// `session/load` params that name the session and send `text` as its system prompt.
fn loadParamsWithPrompt(alloc: Allocator, session_id: []const u8, text: []const u8) ![]u8 {
    return alloc.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[],\"systemPrompt\":{{\"mode\":\"append\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{ session_id, text });
}

/// The system prompt a turn starting now would take.
fn turnPromptCopy(alloc: Allocator, session: *server.ActiveSessionState) ![]u8 {
    session.settings_mutex.lockUncancelable(io_mod.getIo());
    defer session.settings_mutex.unlock(io_mod.getIo());
    return server.dupClientSystemPromptLocked(alloc, session);
}

fn readTraceText(alloc: Allocator, trace_path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &read_buf);
    return reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
}

test "the owner's load with a new system prompt during a turn is answered, and the turn keeps the prompt it started with" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var frames = JoinFrames{ .alloc = alloc };
    defer frames.deinit();
    state.writer = frame_writer.Writer.initCallback(&frames, JoinFrames.write);

    const created_params = try newParamsWithPrompt(alloc, "OLD_CLIENT_PROMPT");
    defer alloc.free(created_params);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = created_params };
    try handleNewSession(&state, arena, &new_msg);
    const active = server.firstSession(&state).?;

    // The turn takes its copy of the prompt as it starts, then runs.
    const turn_prompt = try turnPromptCopy(alloc, active);
    defer alloc.free(turn_prompt);
    try server.claimTurnForTest(&state, alloc, active);
    defer server.releaseTurnForTest(active);

    // The owner loads the session with a new prompt while the turn runs.
    const load_params = try loadParamsWithPrompt(alloc, active.session_id, "NEW_CLIENT_PROMPT");
    defer alloc.free(load_params);
    var load_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/load", .params_raw = load_params };
    try handleLoadSession(&state, arena, &load_msg);
    try std.testing.expect(std.mem.find(u8, frames.bytes.items, "\"id\":2,\"result\"") != null);
    try std.testing.expect(std.mem.find(u8, frames.bytes.items, "\"code\":-32600") == null);

    // The running turn keeps the prompt it started with.
    try std.testing.expect(std.mem.find(u8, turn_prompt, "OLD_CLIENT_PROMPT") != null);
    try std.testing.expect(std.mem.find(u8, turn_prompt, "NEW_CLIENT_PROMPT") == null);

    // The next turn takes the new one.
    const next_prompt = try turnPromptCopy(alloc, active);
    defer alloc.free(next_prompt);
    try std.testing.expect(std.mem.find(u8, next_prompt, "NEW_CLIENT_PROMPT") != null);
    try std.testing.expect(std.mem.find(u8, next_prompt, "OLD_CLIENT_PROMPT") == null);
}

test "a joined client's load with a new system prompt during the owner's turn is answered, and the joined turn keeps its prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    // The owner's state grows the table with its arena, so the table frees with it.
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_frames, JoinFrames.write);

    const created_params = try newParamsWithPrompt(alloc, "OLD_CLIENT_PROMPT");
    defer alloc.free(created_params);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = created_params };
    try handleNewSession(&state, arena, &new_msg);
    const active = server.firstSession(&state).?;

    const turn_prompt = try turnPromptCopy(alloc, active);
    defer alloc.free(turn_prompt);
    try server.claimTurnForTest(&state, alloc, active);
    defer server.releaseTurnForTest(active);

    // A second connection loads the session with a new prompt while the owner's turn runs.
    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, workspace_path);
    defer joiner.deinit();
    joiner.connection_id = 2;
    const load_params = try loadParamsWithPrompt(alloc, active.session_id, "NEW_CLIENT_PROMPT");
    defer alloc.free(load_params);
    var load_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/load", .params_raw = load_params };
    try handleLoadSession(&joiner, arena, &load_msg);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "\"sh.fx/cwd\"") != null);
    try std.testing.expect(std.mem.find(u8, joiner_frames.bytes.items, "\"code\":-32600") == null);

    try std.testing.expect(std.mem.find(u8, turn_prompt, "OLD_CLIENT_PROMPT") != null);
    const next_prompt = try turnPromptCopy(alloc, active);
    defer alloc.free(next_prompt);
    try std.testing.expect(std.mem.find(u8, next_prompt, "NEW_CLIENT_PROMPT") != null);
}

test "a changed client system prompt is saved with its session, and a restore reads the saved one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(arena);
    defer test_host.deinit();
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
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
    var frames = JoinFrames{ .alloc = alloc };
    defer frames.deinit();
    state.writer = frame_writer.Writer.initCallback(&frames, JoinFrames.write);

    const created_params = try newParamsWithPrompt(alloc, "OLD_CLIENT_PROMPT");
    defer alloc.free(created_params);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = created_params };
    try handleNewSession(&state, arena, &new_msg);
    const active = server.firstSession(&state).?;

    const load_params = try loadParamsWithPrompt(alloc, active.session_id, "NEW_CLIENT_PROMPT");
    defer alloc.free(load_params);
    var load_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/load", .params_raw = load_params };
    try handleLoadSession(&state, arena, &load_msg);
    try std.testing.expect(std.mem.find(u8, frames.bytes.items, "\"id\":2,\"result\"") != null);

    // A restore reads the prompt from the saved session, as a fresh open does.
    const saved = try restoredClientSystemPrompt(alloc, active.v2.?);
    defer alloc.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "NEW_CLIENT_PROMPT") != null);
    try std.testing.expect(std.mem.find(u8, saved, "OLD_CLIENT_PROMPT") == null);
}

test "a joined client's hooks are traced and not applied, while its system prompt applies" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var owner_frames = JoinFrames{ .alloc = alloc };
    defer owner_frames.deinit();
    var owner = try joinTestState(alloc, &test_host, &owner_frames, "/tmp/workspace");
    defer owner.deinit();
    owner.connection_id = 1;
    const session = try openJoinSession(&owner);

    var joiner_frames = JoinFrames{ .alloc = alloc };
    defer joiner_frames.deinit();
    var joiner = try joinTestState(alloc, &test_host, &joiner_frames, "/tmp/elsewhere");
    defer joiner.deinit();
    joiner.connection_id = 2;
    joiner.extensions = sh_fx.Set.initMany(&.{.hooks});
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = "{\"sessionId\":\"session_joined\",\"mcpServers\":[],\"systemPrompt\":{\"mode\":\"append\",\"content\":[{\"type\":\"text\",\"text\":\"JOINED_CLIENT_PROMPT\"}]},\"_meta\":{\"sh.fx/hooks\":{\"captureContent\":true}}}",
    };
    try handleLoadSession(&joiner, alloc, &load_msg);

    // The hooks are traced and the session keeps none; the prompt applies.
    const trace = try readTraceText(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=follower_change_ignored session=session_joined field=hooks") != null);
    try std.testing.expect(std.mem.find(u8, trace, "field=systemPrompt") == null);
    try std.testing.expect(session.observer_hooks == null);
    const applied = try turnPromptCopy(alloc, session);
    defer alloc.free(applied);
    try std.testing.expect(std.mem.find(u8, applied, "JOINED_CLIENT_PROMPT") != null);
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

test "a session/load replays a failed shell call with its saved display output, as these bytes" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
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

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-new.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.host.cfg.allow_acp_mcp = false;
    state.host.cfg.home_override = home_path;
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    const v2 = session.v2.?;
    var calls = [_]types.ToolCall{.{ .id = "call_fail", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = try arena.dupe(u8, "call_fail"),
        .tool_name = try arena.dupe(u8, "shell"),
        .status = .failure,
        .output = try arena.dupe(u8, "exit_code=1\n<stderr>\nraw failure\n</stderr>\n"),
        .display_output = try arena.dupe(u8, "shown failure"),
        .output_bytes = 41,
        .stored_output_bytes = 41,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = try arena.dupe(u8, "Run the check.") },
        .assistant = try arena.dupe(u8, "It failed."),
        .execution = .{ .tool_steps = &steps },
    } };
    try v2.prepareTurn(&turn);
    try v2.commitTurn(turn, types.ConversationLanguage.default());
    const sid = try arena.dupe(u8, session.session_id);
    server.closeSession(&state, session);

    var load_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-load.jsonl", .{ .read = true });
    defer load_capture.close(io_mod.getIo());
    state.writer = .{ .stdout = load_capture };
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{sid}),
    };
    try handleLoadSession(&state, arena, &load_msg);
    try load_capture.sync(io_mod.getIo());
    var read_back = try tmp.dir.openFile(io_mod.getIo(), "acp-load.jsonl", .{});
    defer read_back.close(io_mod.getIo());
    const out = try io_mod.readFileToEnd(alloc, &read_back, 256 * 1024);
    defer alloc.free(out);
    // The saved turn's frames, before the session info (its clock is not fixed).
    const info_line = std.mem.find(u8, out, "\"sessionUpdate\":\"session_info_update\"") orelse return error.MissingSessionInfo;
    const replay = out[0 .. (std.mem.findScalarLast(u8, out[0..info_line], '\n') orelse return error.MissingSessionInfo) + 1];
    const normalized = try std.mem.replaceOwned(u8, alloc, replay, sid, "<sid>");
    defer alloc.free(normalized);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"Run the check."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_fail","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"false"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_fail","status":"failed","content":[{"type":"content","content":{"type":"text","text":"shown failure"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"It failed."}}}}
        \\
    , normalized);
}

test "a session/load replays a saved subagent call with its report, as these bytes" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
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

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-new.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.host.cfg.allow_acp_mcp = false;
    state.host.cfg.home_override = home_path;
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
    try handleNewSession(&state, arena, &new_msg);
    const session = server.firstSession(&state).?;
    const v2 = session.v2.?;
    var calls = [_]types.ToolCall{.{
        .id = "call_child",
        .name = "subagent",
        .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"inspector\",\"message\":\"Inspect the workspace.\"}}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = try arena.dupe(u8, "call_child"),
        .tool_name = try arena.dupe(u8, "subagent"),
        .status = .success,
        .output = try arena.dupe(u8, "child inspection complete"),
        .output_bytes = 25,
        .stored_output_bytes = 25,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = try arena.dupe(u8, "Delegate workspace inspection.") },
        .assistant = try arena.dupe(u8, "The inspector reports back."),
        .execution = .{ .tool_steps = &steps },
    } };
    try v2.prepareTurn(&turn);
    try v2.commitTurn(turn, types.ConversationLanguage.default());
    const sid = try arena.dupe(u8, session.session_id);
    server.closeSession(&state, session);

    var load_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-load.jsonl", .{ .read = true });
    defer load_capture.close(io_mod.getIo());
    state.writer = .{ .stdout = load_capture };
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{sid}),
    };
    try handleLoadSession(&state, arena, &load_msg);
    try load_capture.sync(io_mod.getIo());
    var read_back = try tmp.dir.openFile(io_mod.getIo(), "acp-load.jsonl", .{});
    defer read_back.close(io_mod.getIo());
    const out = try io_mod.readFileToEnd(alloc, &read_back, 256 * 1024);
    defer alloc.free(out);
    const info_line = std.mem.find(u8, out, "\"sessionUpdate\":\"session_info_update\"") orelse return error.MissingSessionInfo;
    const replay = out[0 .. (std.mem.findScalarLast(u8, out[0..info_line], '\n') orelse return error.MissingSessionInfo) + 1];
    const normalized = try std.mem.replaceOwned(u8, alloc, replay, sid, "<sid>");
    defer alloc.free(normalized);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"Delegate workspace inspection."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_child","name":"subagent","title":"inspector · Inspect the workspace.","kind":"other","status":"pending","rawInput":{"request":{"action":"message","agent":"inspector","message":"Inspect the workspace."}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_child","status":"completed","content":[{"type":"content","content":{"type":"text","text":"child inspection complete"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"The inspector reports back."}}}}
        \\
    , normalized);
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
        var test_host = server.testHost(arena);
        defer test_host.deinit();
        var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
        defer state.deinit();
        state.host.cfg.auth_mode = .host_managed;
        state.credential_source = .host_managed;
        state.host.cfg.allow_acp_mcp = false;
        state.host.cfg.home_override = home_path;
        state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

        var new_msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/new",
            .params_raw = "{\"mcpServers\":[]}",
        };
        try handleNewSession(&state, arena, &new_msg);
        const v2 = server.firstSession(&state).?.v2.?;
        try v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("initial turn") },
            .assistant = @constCast("initial reply"),
        } }, types.ConversationLanguage.default());
        _ = try v2.recordInputAccepted("undelivered steer one");
        _ = try v2.recordInputAccepted("undelivered steer two");
        const sid = try arena.dupe(u8, server.firstSession(&state).?.session_id);
        server.closeSession(&state, server.firstSession(&state).?);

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
        try std.testing.expectEqual(@as(usize, 1), server.firstSession(&state).?.session_rt.agent.history.items.len);

        // A second restore does not report them again.
        server.closeSession(&state, server.firstSession(&state).?);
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

/// The `session/update` lines of `out` that a history replay sends, with the
/// session id shown as `<sid>` and each random 32-digit message id as `<id>`.
/// The caller frees the result.
fn replayLinesForTest(alloc: Allocator, out: []const u8, sid: []const u8) ![]u8 {
    const kinds = [_][]const u8{ "user_message_chunk", "agent_message_chunk", "tool_call", "tool_call_update", "compaction_update" };
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(alloc);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        for (kinds) |kind| {
            var tag_buf: [64]u8 = undefined;
            const tag = try std.mem.print(&tag_buf, "\"sessionUpdate\":\"{s}\"", .{kind});
            if (std.mem.find(u8, line, "\"method\":\"session/update\"") != null and std.mem.find(u8, line, tag) != null) {
                try kept.appendSlice(alloc, line);
                try kept.append(alloc, '\n');
                break;
            }
        }
    }
    const named = try std.mem.replaceOwned(u8, alloc, kept.items, sid, "<sid>");
    defer alloc.free(named);
    return hideRandomIdsForTest(alloc, named);
}

/// `text` with each random 32-digit id shown as `<id>`. The caller frees the result.
fn hideRandomIdsForTest(alloc: Allocator, text: []const u8) ![]u8 {
    var hidden: std.ArrayList(u8) = .empty;
    errdefer hidden.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        var end = index;
        while (end < text.len and std.ascii.isHex(text[end]) and !std.ascii.isUpper(text[end])) end += 1;
        if (end - index == 32) {
            try hidden.appendSlice(alloc, "<id>");
        } else if (end > index) {
            try hidden.appendSlice(alloc, text[index..end]);
        } else {
            try hidden.append(alloc, text[index]);
            end = index + 1;
        }
        index = end;
    }
    return hidden.toOwnedSlice(alloc);
}

// Pins the bytes a `session/load` replays to a client that lists tool calls,
// steering and compactions, and to a plain one: user text and an image, the
// agent's text, a shell call with its command result, an MCP call with its
// recorded server and title, absorbed steering, a compaction, and the notice
// for an accepted prompt that was not delivered. The expected bytes are the
// ones fx sent before the replay's senders moved to `src/protocol/libfx/`.
test "a session/load replays every kind of saved item with the same bytes for each kind of client" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Client = struct { rich: bool, expected: []const u8 };
    const clients = [_]Client{
        .{ .rich = true, .expected =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"Build it and look at this."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"image","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==","mimeType":"image/png"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"Running the build."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_run","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"printf ok"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_run","status":"completed","content":[{"type":"content","content":{"type":"text","text":"exit_code=0\n<stdout>\nok\n</stdout>\n"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-2","content":{"type":"text","text":"The build passed."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-3","content":{"type":"text","text":"Also check the docs."},"_meta":{"sh.fx/steerInput":{"requestId":null}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_docs","name":"mcp_docs_search","title":"Search the docs","kind":"other","status":"pending","rawInput":{"query":"replay"},"_meta":{"sh.fx/toolCall":{"internal":false,"mcp":{"server":"docs","tool":"search"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_docs","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Found 3 pages."}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-4","content":{"type":"text","text":"Done."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"completed"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-2-0","content":{"type":"text","text":"Anything else?"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-2-1","content":{"type":"text","text":"No."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"1 prompt you sent before fx stopped was not delivered:\n\nPlease update the README too."}}}}
        ++ "\n" },
        .{ .rich = false, .expected =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"text","text":"Build it and look at this."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-0","content":{"type":"image","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==","mimeType":"image/png"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-1","content":{"type":"text","text":"Running the build."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_run","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"printf ok"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_run","status":"completed","content":[{"type":"content","content":{"type":"text","text":"exit_code=0\n<stdout>\nok\n</stdout>\n"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-2","content":{"type":"text","text":"The build passed."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-1-3","content":{"type":"text","text":"Also check the docs."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call","toolCallId":"call_docs","name":"mcp_docs_search","title":"Search the docs","kind":"other","status":"pending","rawInput":{"query":"replay"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_docs","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Found 3 pages."}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-1-4","content":{"type":"text","text":"Done."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"user_message_chunk","messageId":"turn-2-0","content":{"type":"text","text":"Anything else?"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"turn-2-1","content":{"type":"text","text":"No."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"1 prompt you sent before fx stopped was not delivered:\n\nPlease update the README too."}}}}
        ++ "\n" },
    };
    for (clients) |client| {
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

        var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-new.jsonl", .{ .read = true });
        defer capture.close(io_mod.getIo());
        var test_host = server.testHost(arena);
        defer test_host.deinit();
        var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
        defer state.deinit();
        state.host.cfg.auth_mode = .host_managed;
        state.credential_source = .host_managed;
        state.host.cfg.allow_acp_mcp = false;
        state.host.cfg.home_override = home_path;
        state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
        if (client.rich) {
            state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .prompt_delivery });
            state.client_compaction = true;
        }

        var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
        try handleNewSession(&state, arena, &new_msg);
        const session = server.firstSession(&state).?;
        const v2 = session.v2.?;
        try session.tool_identities.remember(state.host.alloc, .{ .v2 = v2 }, "mcp_docs_search", .{
            .server = try arena.dupe(u8, "docs"),
            .tool = try arena.dupe(u8, "search"),
            .title = try arena.dupe(u8, "Search the docs"),
        });

        const png = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0, 0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82 };
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&png, &digest, .{});
        const digest_hex = std.fmt.bytesToHex(digest, .lower);
        var images = [_]types.ImageAttachment{.{
            .id = 1,
            .path = try arena.dupe(u8, "shot.png"),
            .media_type = try arena.dupe(u8, "image/png"),
            .inline_data = try arena.dupe(u8, &png),
            .snapshot_sha256 = try arena.dupe(u8, &digest_hex),
        }};
        var calls_one = [_]types.ToolCall{.{ .id = "call_run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok\"}" }};
        var results_one = [_]types.PersistedToolResult{.{
            .tool_call_id = try arena.dupe(u8, "call_run"),
            .tool_name = try arena.dupe(u8, "shell"),
            .status = .success,
            .output = try arena.dupe(u8, "exit_code=0\n<stdout>\nok\n</stdout>\n"),
            .output_bytes = 31,
            .stored_output_bytes = 31,
        }};
        var calls_two = [_]types.ToolCall{.{ .id = "call_docs", .name = "mcp_docs_search", .arguments_json = "{\"query\":\"replay\"}" }};
        var results_two = [_]types.PersistedToolResult{.{
            .tool_call_id = try arena.dupe(u8, "call_docs"),
            .tool_name = try arena.dupe(u8, "mcp_docs_search"),
            .status = .success,
            .output = try arena.dupe(u8, "Found 3 pages."),
            .output_bytes = 14,
            .stored_output_bytes = 14,
        }};
        var steps = [_]types.ToolExecutionStep{
            .{ .assistant = try arena.dupe(u8, "Running the build."), .tool_calls = &calls_one, .tool_results = &results_one },
            .{ .tool_calls = &calls_two, .tool_results = &results_two },
        };
        var steering = [_]types.PersistedSteering{.{
            .text = try arena.dupe(u8, "Also check the docs."),
            .assistant_prefix = try arena.dupe(u8, "The build passed."),
            .after_tool_step_count = 1,
        }};
        var first_turn: types.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = try arena.dupe(u8, "Build it and look at this."), .images = &images },
            .assistant = try arena.dupe(u8, "Done."),
            .execution = .{ .tool_steps = &steps, .steering = &steering },
        } };
        try v2.prepareTurn(&first_turn);
        try v2.commitTurn(first_turn, types.ConversationLanguage.default());
        try v2.commitCompaction(.{ .summary = try arena.dupe(u8, "The build passed."), .removed_turn_count = 1, .compaction_count = 1 }, false, null);
        try v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = try arena.dupe(u8, "Anything else?") },
            .assistant = try arena.dupe(u8, "No."),
        } }, types.ConversationLanguage.default());
        _ = try v2.recordInputAccepted("Please update the README too.");
        const sid = try arena.dupe(u8, session.session_id);
        server.closeSession(&state, session);

        var load_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-load.jsonl", .{ .read = true });
        defer load_capture.close(io_mod.getIo());
        state.writer = .{ .stdout = load_capture };
        var load_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = "session/load",
            .params_raw = try arena.print("{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}", .{sid}),
        };
        try handleLoadSession(&state, arena, &load_msg);
        try load_capture.sync(io_mod.getIo());
        var read_back = try tmp.dir.openFile(io_mod.getIo(), "acp-load.jsonl", .{});
        defer read_back.close(io_mod.getIo());
        const out = try io_mod.readFileToEnd(alloc, &read_back, 256 * 1024);
        defer alloc.free(out);
        const replayed = try replayLinesForTest(alloc, out, sid);
        defer alloc.free(replayed);
        try std.testing.expectEqualStrings(client.expected, replayed);
    }
}

/// `out` with `replacements` made and each ISO 8601 time shown as `<time>`.
/// The caller frees the result.
fn infoLinesForTest(alloc: Allocator, out: []const u8, replacements: []const [2][]const u8) ![]u8 {
    var text = try alloc.dupe(u8, out);
    errdefer alloc.free(text);
    for (replacements) |pair| {
        const next = try std.mem.replaceOwned(u8, alloc, text, pair[0], pair[1]);
        alloc.free(text);
        text = next;
    }
    var shown: std.ArrayList(u8) = .empty;
    errdefer shown.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        // A time such as 2026-12-02T10:04:44.123Z.
        if (index + 20 <= text.len and std.ascii.isDigit(text[index]) and text[index + 4] == '-' and text[index + 10] == 'T') {
            if (std.mem.findScalarPos(u8, text, index, 'Z')) |end| if (end - index <= 24) {
                try shown.appendSlice(alloc, "<time>");
                index = end + 1;
                continue;
            };
        }
        try shown.append(alloc, text[index]);
        index += 1;
    }
    alloc.free(text);
    return shown.toOwnedSlice(alloc);
}

// Pins the bytes a client gets for a new session's config options and modes,
// and for a turn's session info and usage updates, for a client that lists
// `sh.fx/permissionMode` and for a plain one. The expected bytes are the ones
// fx sent before the writers moved to `src/protocol/libfx/session_info.zig`.
test "a session's info, usage and config options reach each kind of client with the same bytes" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Client = struct { rich: bool, expected: []const u8 };
    const clients = [_]Client{
        .{ .rich = true, .expected =
        \\{"jsonrpc":"2.0","id":1,"result":{"sessionId":"<sid>","configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes","_meta":{"sh.fx/permissionMode":"ask"}},{"value":"inspect","name":"Inspect","description":"Inspect a workspace","_meta":{"sh.fx/permissionMode":"ask"}}]},{"id":"effort","name":"Reasoning Effort","description":"Controls how much the model thinks before responding","category":"thought_level","type":"select","currentValue":"auto","options":[{"value":"auto","name":"default"},{"value":"low","name":"low"},{"value":"high","name":"high"}]},{"id":"fast","name":"Fast Mode","description":"Uses the model's fast lane","category":"model_config","type":"select","currentValue":"false","options":[{"value":"false","name":"off"},{"value":"true","name":"on"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"available_commands_update","availableCommands":[]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"session_info_update","title":"Untitled session","updatedAt":"<time>"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"usage_update","used":4096,"size":200000}}}
        ++ "\n" },
        .{ .rich = false, .expected =
        \\{"jsonrpc":"2.0","id":1,"result":{"sessionId":"<sid>","configOptions":[{"id":"provider","name":"Provider","category":"model_config","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"Vercel AI Gateway"},{"value":"codex","name":"Codex subscription"},{"value":"grok","name":"Grok subscription"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"test/model","options":[{"value":"test/model","name":"test/model"}]},{"id":"mode","name":"Session Mode","description":"Controls how the agent requests permission","category":"mode","type":"select","currentValue":"inspect","options":[{"value":"review","name":"Review","description":"Review changes"},{"value":"inspect","name":"Inspect","description":"Inspect a workspace"}]},{"id":"effort","name":"Reasoning Effort","description":"Controls how much the model thinks before responding","category":"thought_level","type":"select","currentValue":"auto","options":[{"value":"auto","name":"default"},{"value":"low","name":"low"},{"value":"high","name":"high"}]},{"id":"fast","name":"Fast Mode","description":"Uses the model's fast lane","category":"model_config","type":"select","currentValue":"false","options":[{"value":"false","name":"off"},{"value":"true","name":"on"}]}],"modes":{"currentModeId":"inspect","availableModes":[{"id":"review","name":"Review","description":"Review changes"},{"id":"inspect","name":"Inspect","description":"Inspect a workspace"}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"available_commands_update","availableCommands":[]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"session_info_update","title":"Untitled session","updatedAt":"<time>"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"<sid>","update":{"sessionUpdate":"usage_update","used":4096,"size":200000}}}
        ++ "\n" },
    };
    for (clients) |client| {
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

        var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-new.jsonl", .{ .read = true });
        defer capture.close(io_mod.getIo());
        var test_host = server.testHost(arena);
        defer test_host.deinit();
        var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
        defer state.deinit();
        state.host.cfg.auth_mode = .host_managed;
        state.credential_source = .host_managed;
        state.host.cfg.allow_acp_mcp = false;
        state.host.cfg.home_override = home_path;
        state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);
        if (client.rich) state.extensions = sh_fx.Set.initMany(&.{.permission_mode});
        // A model with a context window, two effort levels and a fast lane, so the usage
        // update is sent and the effort and fast options are listed.
        const StandIn = struct {
            fn capabilities(_: []const u8) model_capabilities.Capabilities {
                return .{
                    .context_window = 200_000,
                    .reasoning_efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
                        types.ReasoningEffort.literal("low"),
                        types.ReasoningEffort.literal("high"),
                    }),
                    .supports_fast_mode = true,
                };
            }
        };
        state.host.cfg.provider_set.gateway.fallback_model_capabilities_fn = StandIn.capabilities;

        var new_msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{\"mcpServers\":[]}" };
        try handleNewSession(&state, arena, &new_msg);
        const session = server.firstSession(&state).?;
        session.context_used.store(4096, .release);
        try sendTurnSessionInfoUpdate(session, alloc, true);
        try sendTurnSessionUsageUpdate(session, session.model, session.provider, session.providerSet(state.host), alloc);
        try capture.sync(io_mod.getIo());

        var read_back = try tmp.dir.openFile(io_mod.getIo(), "acp-new.jsonl", .{});
        defer read_back.close(io_mod.getIo());
        const out = try io_mod.readFileToEnd(alloc, &read_back, 256 * 1024);
        defer alloc.free(out);
        const shown = try infoLinesForTest(alloc, out, &.{
            .{ session.session_id, "<sid>" },
            .{ workspace_path, "<workspace>" },
            .{ home_path, "<home>" },
        });
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(client.expected, shown);
    }
}

// X102. A load reports an accepted input that never reached a turn with a "not delivered" notice, and
// then withdraws it. When that notice cannot be sent, the client never saw it, so the input stays
// pending and the next load reports it (`tests/tla/session/AcceptedInput.tla` NoSilentDrop,
// a2_withdraw_unshown).
test "eb03: a failed ACP restore notice leaves the accepted input pending for the next load" {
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.host.cfg.allow_acp_mcp = false;
    state.host.cfg.home_override = home_path;
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = server.firstSession(&state).?.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("kept despite acp notice error");
    const sid = try arena.dupe(u8, server.firstSession(&state).?.session_id);
    server.closeSession(&state, server.firstSession(&state).?);

    const FailingWriter = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {
            return error.BrokenPipe;
        }
    };
    var sink: u8 = 0;
    state.writer = frame_writer.Writer.initCallback(&sink, FailingWriter.write);
    const reopened = try session_adapter.Session.resumeSession(alloc, &state.host.store.?, .{ .id = sid }, workspace_path, .acp);
    var reopened_session: server.ActiveSessionState = .{
        .session_id = try alloc.dupe(u8, sid),
        .v2 = reopened,
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
    };
    defer {
        reopened_session.session_rt.deinit(alloc);
        alloc.free(reopened_session.session_id);
        alloc.free(reopened_session.model);
        if (reopened_session.v2) |s| s.close();
    }
    const member = try server.newMember(alloc, &state);
    defer member.destroy();

    try notifyPendingAcceptedInputs(member, &reopened_session, alloc);
    {
        var remaining = try reopened.pendingAcceptedInputs(alloc);
        defer remaining.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), remaining.ids.len);
    }

    // The next load on the same open handle sends the notice, and then withdraws the input.
    var second_calls: usize = 0;
    const CountWriter = struct {
        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    };
    state.writer = frame_writer.Writer.initCallback(&second_calls, CountWriter.write);
    try notifyPendingAcceptedInputs(member, &reopened_session, alloc);
    try std.testing.expect(second_calls > 0);
    {
        var remaining = try reopened.pendingAcceptedInputs(alloc);
        defer remaining.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
    }

    // A load after that sees the withdrawal at seq > opened_last_seq, and sends nothing.
    var third_calls: usize = 0;
    state.writer = frame_writer.Writer.initCallback(&third_calls, CountWriter.write);
    try notifyPendingAcceptedInputs(member, &reopened_session, alloc);
    try std.testing.expectEqual(@as(usize, 0), third_calls);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.host.cfg.allow_acp_mcp = false;
    state.host.cfg.home_override = home_path;
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = server.firstSession(&state).?.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("lock-free acp scan");
    const sid = try arena.dupe(u8, server.firstSession(&state).?.session_id);
    server.closeSession(&state, server.firstSession(&state).?);

    const reopened = try session_adapter.Session.resumeSession(alloc, &state.host.store.?, .{ .id = sid }, workspace_path, .acp);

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

    var reopened_session: server.ActiveSessionState = .{
        .session_id = try alloc.dupe(u8, sid),
        .v2 = reopened,
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
    };
    defer {
        reopened_session.session_rt.deinit(alloc);
        alloc.free(reopened_session.session_id);
        alloc.free(reopened_session.model);
        if (reopened_session.v2) |s| s.close();
    }
    const member = try server.newMember(alloc, &state);
    defer member.destroy();

    var ctx = SyncWriter{ .mutex = &reopened_session.session_write_mutex };
    defer ctx.frames.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&ctx, SyncWriter.write);

    const holder = try std.Thread.spawn(.{}, SyncWriter.holdLock, .{&ctx});
    ctx.locked_ready.waitUncancelable(io_mod.getIo());
    try notifyPendingAcceptedInputs(member, &reopened_session, alloc);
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
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace_path, capture);
    defer state.deinit();
    state.host.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.host.cfg.allow_acp_mcp = false;
    state.host.cfg.home_override = home_path;
    state.host.store = try session_adapter.Store.open(state.host.alloc, home_path, image_snapshots.host);

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    const v2 = server.firstSession(&state).?.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("keep across failed acp scan");
    const sid = try arena.dupe(u8, server.firstSession(&state).?.session_id);
    server.closeSession(&state, server.firstSession(&state).?);

    var notice_capture = try tmp.dir.createFile(io_mod.getIo(), "acp-err-notice.jsonl", .{ .read = true });
    defer notice_capture.close(io_mod.getIo());
    state.writer = .{ .stdout = notice_capture };

    const reopened = try session_adapter.Session.resumeSession(alloc, &state.host.store.?, .{ .id = sid }, workspace_path, .acp);
    var reopened_session: server.ActiveSessionState = .{
        .session_id = try alloc.dupe(u8, sid),
        .v2 = reopened,
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = workspace_path,
        .api_key = &.{},
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
    };
    var reopened_open = true;
    defer if (reopened_open) {
        reopened_session.session_rt.deinit(alloc);
        alloc.free(reopened_session.session_id);
        alloc.free(reopened_session.model);
        if (reopened_session.v2) |s| s.close();
    };
    const member = try server.newMember(alloc, &state);
    defer member.destroy();

    const log_rel = try std.Io.Dir.path.join(alloc, &.{ "home", ".fx", "sessions", "v2", sid, "log.jsonl" });
    defer alloc.free(log_rel);
    const saved_log = try tmp.dir.readFileAlloc(io_mod.getIo(), log_rel, alloc, .limited(1 << 20));
    defer alloc.free(saved_log);
    {
        var f = try tmp.dir.openFile(io_mod.getIo(), log_rel, .{ .mode = .read_write });
        defer f.close(io_mod.getIo());
        try f.writePositionalAll(io_mod.getIo(), "not valid json\n", 0);
    }

    try notifyPendingAcceptedInputs(member, &reopened_session, alloc);
    try notice_capture.sync(io_mod.getIo());
    var read_out = try tmp.dir.openFile(io_mod.getIo(), "acp-err-notice.jsonl", .{});
    defer read_out.close(io_mod.getIo());
    const out = try io_mod.readFileToEnd(alloc, &read_out, 64 * 1024);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "Couldn't restore prompts sent before fx stopped: corrupt.") != null);

    // Close the reopened session, restore log.jsonl, and verify the accepted record is still pending.
    reopened_open = false;
    reopened_session.session_rt.deinit(alloc);
    alloc.free(reopened_session.session_id);
    alloc.free(reopened_session.model);
    if (reopened_session.v2) |s| s.close();

    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = log_rel, .data = saved_log });
    const retry = try session_adapter.Session.resumeSession(alloc, &state.host.store.?, .{ .id = sid }, workspace_path, .acp);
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

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    test_host.cfg = .{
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
    };
    var state: server.ServerState = .{
        .alloc = alloc,
        .host = &test_host,
        .writer = undefined,
    };

    var configs: mcp_servers.OwnedServerConfigs = .{};
    defer configs.deinit(alloc);
    try appendMcpConfigs(&state, alloc, "{\"_meta\":{\"sh.fx/profileMcpServers\":true}}", workspace, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.items.len);
    try std.testing.expectEqualStrings("mod_srv", configs.items.items[0].name);
    try std.testing.expectEqual(mcp_contract.ConfigSource.mod, configs.items.items[0].source);
    try std.testing.expectEqualStrings("alpha", configs.items.items[0].mod_name.?);
    try std.testing.expect(configs.mod_pins != null);
    try std.testing.expectEqual(@as(usize, 1), configs.notes.len);
    try std.testing.expect(std.mem.find(u8, configs.notes[0], "alpha, beta") != null);
}

test "FXC-2427: an MCP identity lookup that runs out of memory fails the session replay" {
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
    try std.testing.expect(mcp.catalog.hasTool("mcp_fake_echo", .unrestricted));
    {
        var check = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer check.deinit();
        try std.testing.expect((try mcp.catalog.toolIdentity(check.allocator(), "mcp_fake_echo")) != null);
    }

    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(std.testing.allocator);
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
    var live_host: FxReplayHost = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
        .mcp = &mcp,
        .identities = &identities,
    };
    var recorded_host: FxReplayHost = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
        .identities = &identities,
    };

    // Each allocation in turn fails, once. An out-of-memory error that the
    // replay swallows shows up as a success after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        if (history_replay.planToolCallFrame(once.allocator(), testPlanView(&live_host), call, null)) |_| {
            if (once.induced) {
                const swallowed: anyerror = error.SwallowedOutOfMemory;
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), swallowed);
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // FXC-2586: without a live catalog the replay reads the recorded
    // identity, and its out-of-memory errors fail the replay too.
    fail_index = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        if (history_replay.planToolCallFrame(once.allocator(), testPlanView(&recorded_host), call, null)) |_| {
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

test "FXC-2586: session replay uses the live MCP identity over the recorded one, and the recorded one without a live catalog" {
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
    try std.testing.expect(mcp.catalog.hasTool("mcp_fake_echo", .unrestricted));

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
    var live_host: FxReplayHost = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
        .mcp = &mcp,
        .identities = &identities,
    };
    var recorded_host: FxReplayHost = .{
        .alloc = std.testing.allocator,
        .workspace_root = "/tmp/workspace",
        .sources = &sources,
        .identities = &identities,
    };
    const call: types.ToolCall = .{ .id = "call_1", .name = "mcp_fake_echo", .arguments_json = "{}" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const live = try history_replay.planToolCallFrame(arena_state.allocator(), testPlanView(&live_host), call, null);
    try std.testing.expectEqualStrings("echo", live.title);
    try std.testing.expectEqualStrings("fake", live.meta.mcp.?.server);

    const recorded = try history_replay.planToolCallFrame(arena_state.allocator(), testPlanView(&recorded_host), call, null);
    try std.testing.expectEqualStrings("Recorded title", recorded.title);
}

/// A host adapter that gives its facts unmasked, as a careless host would: the replay must still
/// mask every text it encodes from them.
const PlantedUnmaskedReplayHost = struct {
    const planted_secret = "plantedsecret0123456789";
    const target = "MY_API_KEY=" ++ planted_secret;

    turn: types.HistoryTurn,

    fn of(ctx: *anyopaque) *PlantedUnmaskedReplayHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn visitHistory(ctx: *anyopaque, _: Allocator, walk: *history_replay.HistoryWalk) anyerror!void {
        try walk.appendNumbered(of(ctx).turn, 1);
    }

    fn displayTarget(_: *anyopaque, arena: Allocator, registry: tool_dispatch.Registry, call: types.ToolCall) anyerror!?[]const u8 {
        const spec = registry.lookup(call.name) orelse return null;
        if (spec.executor_kind != .read_tool_result) return null;
        return try arena.dupe(u8, target);
    }

    fn recordSource(_: *anyopaque, _: tool_dispatch.Registry, _: types.ToolCall, _: types.PersistedToolResult) Allocator.Error!void {}

    fn mcpIdentity(_: *anyopaque, arena: Allocator, _: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        return .{
            .server = try arena.dupe(u8, "fake"),
            .tool = try arena.dupe(u8, "echo"),
            .title = try arena.dupe(u8, "Echo " ++ target),
        };
    }

    fn loadImage(_: *anyopaque, _: Allocator, _: types.ImageAttachment) anyerror!history_replay.ReplayImage {
        return error.ImageUnavailable;
    }

    const ops: history_replay.ReplayView.Ops = .{
        .visit_history = visitHistory,
        .display_target = displayTarget,
        .record_source = recordSource,
        .mcp_identity = mcpIdentity,
        .load_image = loadImage,
    };
};

fn appendCapturedFrame(context: ?*anyopaque, bytes: []const u8) anyerror!void {
    const out: *std.Io.Writer.Allocating = @ptrCast(@alignCast(context.?));
    try out.writer.writeAll(bytes);
}

test "a host adapter that gives unmasked facts still replays them masked" {
    const alloc = std.testing.allocator;
    var calls = [_]types.ToolCall{
        .{ .id = "read", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-0123.bin\"}}" },
        .{ .id = "mcp", .name = "mcp_fake_echo", .arguments_json = "{\"text\":\"MY_API_KEY=" ++ PlantedUnmaskedReplayHost.planted_secret ++ "\"}" },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..] }};
    var planted: PlantedUnmaskedReplayHost = .{ .turn = .{ .assistant = .{
        .user = .{ .text = @constCast("read it") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } } };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var writer = frame_writer.Writer.initCallback(&out, appendCapturedFrame);
    const view: history_replay.ReplayView = .{
        .context = &planted,
        .ops = &PlantedUnmaskedReplayHost.ops,
        .session_id = "session-1",
        .registry = builtin_tools.registry,
        .client = .{ .writer = &writer, .extensions = sh_fx.Set.initMany(&.{.tool_call}), .client_compaction = true, .steer_input = true },
    };
    try history_replay.sendSavedHistory(view, alloc);

    const bytes = out.written();
    try std.testing.expect(std.mem.find(u8, bytes, "\"toolCallId\":\"read\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"toolCallId\":\"mcp\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "MY_API_KEY=[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, bytes, PlantedUnmaskedReplayHost.planted_secret) == null);
}

test "FXC-2245: ACP history replay uses display_output when present and falls back to output" {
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
    var capture = try tmp.dir.createFile(io_mod.getIo(), "fxc2245-replay.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var test_host = server.testHost(arena);
    defer test_host.deinit();
    var state = try initAcpSessionTestState(&test_host, arena, workspace, capture);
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
    try sendTestHistoryTurn(&state, arena, "session-fxc2245", .{ .assistant = .{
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
