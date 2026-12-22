//! fx's side of the MCP engine. One thread owns the engine, which is
//! single-threaded: other threads send it requests through a queue, wake it,
//! and read copied status snapshots. The owner turns fx's MCP config into the
//! engine's servers (`config.zig`), keeps sign-in credentials
//! (`credentials.zig`), and runs logins on a loopback listener (`login.zig`).
//!
//! TLA+ models: `tests/tla/mcp_host/HostLifecycle.tla`,
//! `tests/tla/mcp_host/SignIn.tla`, `tests/tla/mcp_host/SharedLogins.tla`, and
//! `tests/tla/mcp_host/ElicitationRouting.tla`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const observation = @import("../agent/runtime/observation.zig");
const mcp = @import("../../mcp/mcp.zig");
const process_door = @import("process_door.zig");
const process_group = @import("../shared/process_group.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const mods_included = @import("../config/experiment_build.zig").native;
const mods = if (mods_included) @import("../mods/mods.zig") else struct {};
const debug_trace = @import("../shared/debug_trace.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_opener = @import("../hosts/url_opener.zig");
const secret = @import("../auth/secret.zig");
const config = @import("config.zig");
const credentials = @import("credentials.zig");
const dropped_logins = @import("dropped_logins.zig");
const kept_sign_outs = @import("kept_sign_outs.zig");
const login_words = @import("login_words.zig");
const local_time = @import("../shared/local_time.zig");
const sign_in_events = @import("sign_in_events.zig");
const loopback = @import("login.zig");
const elicitation = @import("../mcp/elicitation.zig");
const core_mrtr = @import("../mcp/mrtr.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const json_decode = @import("../shared/json_decode.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_depth = @import("../shared/json_depth.zig");
const shared_servers = @import("shared_servers.zig");
const dropped_tools = @import("dropped_tools.zig");
const owner_core = @import("owner_core.zig");
const share_key = @import("share_key.zig");
const saved_tool_names = @import("saved_tool_names.zig");
const command_check = @import("command_check.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;

/// A login waits this long for the browser to come back.
const login_timeout_ms: i64 = 5 * 60 * 1000;
/// A new login waits this long for the server to answer a request with it,
/// past the engine's own start timeout: the owner ends the sign-in then.
const confirm_wait_ms: i64 = 45 * 1000;
/// How long after a refused new login the saved login that the host takes back is the one from
/// before it. The next request, status or verb takes it back within moments; a login saved by
/// another fx after this long is a new login, and fx says so.
const refusal_pickup_ms: i64 = 30 * 1000;
/// The longest the owner sleeps; a `wake` ends it sooner.
const idle_wait_ms: u32 = 1000;
/// How long a logout waits for its revocation, as the engine's `close` does.
const revoke_wait_ms: i64 = 2000;
/// How long a sent refresh waits for its answer, the engine's own timeout,
/// which `config.zig` keeps for every server: the longest step a refresh
/// lock's holder takes between its stamps (`credentials.Store.refreshHolderStopped`).
const refresh_answer_ms: i64 = (@FieldType(mcp.engine.Options, "timeouts"){}).refresh_ms;
/// How often a refresh waiting for that lock tries it again.
const refresh_retry_ms: u32 = 20;

/// For a program that exits next: every stdio server it
/// runs gets SIGTERM and nothing waits, so quitting takes no longer with
/// servers than without. Hosts, their threads, and their memory are left to
/// the exiting process, and a logout already waited for its revocation.
pub fn signalServersForExit() void {
    if (comptime host_target.is_wasm) return;
    mcp.stdio.signalAllForExit(io_mod.getIo());
}

/// How many of the servers `signalServersForExit` signalled still run.
pub fn serversLeftForExit() usize {
    if (comptime host_target.is_wasm) return 0;
    return mcp.stdio.runningForExit(io_mod.getIo());
}

/// Retired runtimes, in the whole program, from when they were replaced until
/// their servers are gone: still in use by calls that began on them, or stopping
/// on a thread of their own (`Host.stop`). Until then, no other runtime takes a
/// request that could start a server, so one never runs twice.
var retiring: std.atomic.Value(u32) = .init(0);
/// Retired runtimes from when they were replaced until the host that holds them
/// is freed, after their servers are gone and their store cleanups have ended
/// (`waitRetired`).
var retired_unfreed: std.atomic.Value(u32) = .init(0);
/// How often a held runtime looks again.
const retiring_wait_ms: u32 = 50;

fn retireStarted() void {
    _ = retiring.fetchAdd(1, .acq_rel);
    _ = retired_unfreed.fetchAdd(1, .acq_rel);
}

/// A retired runtime's servers are gone: the others may start theirs. Its store
/// cleanups may still run, and its host is not freed yet.
fn retiredServersGone() void {
    _ = retiring.fetchSub(1, .acq_rel);
}

/// The host that held a retired runtime is freed, after `teardown` counted its
/// servers as gone.
pub fn retiredHostFreed() void {
    _ = retired_unfreed.fetchSub(1, .acq_rel);
}

/// A retired runtime's servers are gone and its host is freed, in one step.
fn retireEnded() void {
    retiredServersGone();
    retiredHostFreed();
}

/// How often a wait for the retired runtimes looks again, in milliseconds.
const retire_poll_ms: u32 = 5;

/// Waits until every retired runtime's servers are gone, its store cleanups have ended, and its host is freed.
pub fn waitRetired() void {
    if (retired_unfreed.load(.acquire) != 0) input_loop_guard.noteBlockingWork(.mcp_retired_wait);
    while (retired_unfreed.load(.acquire) != 0) io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
}

/// `waitRetired` for a test that must fail instead of hang: whether every retired runtime's servers are gone and its
/// host is freed within `limit_ms`. Not in any other build.
pub fn retiredGoneWithin(limit_ms: u32) bool {
    if (!builtin.is_test) @compileError("retiredGoneWithin is for tests");
    var waited: u32 = 0;
    while (retired_unfreed.load(.acquire) != 0) : (waited += retire_poll_ms) {
        if (waited >= limit_ms) return false;
        io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
    }
    return true;
}

/// Test only: how many cancels a `teardown` caught while it waited for a caller to leave the runtime.
var teardown_cancels: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

fn noteTeardownCancel() void {
    _ = teardown_cancels.fetchAdd(1, .acq_rel);
    io_mod.getIo().futexWake(u32, &teardown_cancels.raw, std.math.maxInt(u32));
}

/// Test only: how many cancels a `teardown` caught while it waited for a caller, for `teardownCanceledSince`.
pub fn teardownCancels() u32 {
    if (!builtin.is_test) @compileError("teardownCancels is for tests");
    return teardown_cancels.load(.acquire);
}

/// Test only: waits until a `teardown` caught a cancel while it waited for a caller after `teardownCancels` was
/// `count`, at most `limit_ms`; whether one did.
pub fn teardownCanceledSince(count: u32, limit_ms: i64) bool {
    if (!builtin.is_test) @compileError("teardownCanceledSince is for tests");
    const deadline = io_mod.milliTimestamp() + limit_ms;
    while (true) {
        const now = teardown_cancels.load(.acquire);
        if (now != count) return true;
        const left = deadline - io_mod.milliTimestamp();
        if (left <= 0) return false;
        // A timeout or a cancel only goes back to the check.
        io_mod.getIo().futexWaitTimeout(u32, &teardown_cancels.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
    }
}

/// Test only: how many cancels a `submit` caught while it waited for the owner to end a request.
var submit_cancels: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

fn noteSubmitCancel() void {
    _ = submit_cancels.fetchAdd(1, .acq_rel);
    io_mod.getIo().futexWake(u32, &submit_cancels.raw, std.math.maxInt(u32));
}

/// Test only: how many cancels a `submit` caught while it waited for the owner, for `submitCanceledSince`.
fn submitCancels() u32 {
    if (!builtin.is_test) @compileError("submitCancels is for tests");
    return submit_cancels.load(.acquire);
}

/// Test only: waits until a `submit` caught a cancel while it waited for the owner after `submitCancels` was
/// `count`, at most `limit_ms`; whether one did.
fn submitCanceledSince(count: u32, limit_ms: i64) bool {
    if (!builtin.is_test) @compileError("submitCanceledSince is for tests");
    const deadline = io_mod.milliTimestamp() + limit_ms;
    while (true) {
        const now = submit_cancels.load(.acquire);
        if (now != count) return true;
        const left = deadline - io_mod.milliTimestamp();
        if (left <= 0) return false;
        // A timeout or a cancel only goes back to the check.
        io_mod.getIo().futexWaitTimeout(u32, &submit_cancels.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
    }
}

pub const State = enum {
    idle,
    connecting,
    ready,
    retrying,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    unsupported,
    missing_env,
    invalid_env,

    /// The state a server in this engine phase is in.
    pub fn ofPhase(phase: engine.Phase) State {
        return switch (phase) {
            .idle => .idle,
            .connecting => .connecting,
            .ready => .ready,
            .backoff => .retrying,
            .failed => .failed,
        };
    }
};

pub const Status = struct {
    name: []const u8,
    source: mcp_contract.ConfigSource,
    mod_name: ?[]const u8 = null,
    transport: mcp_contract.McpTransport,
    /// What the server connects to or runs: its URL, or its command. `publish` takes it from the same server as the
    /// rest of the status, so a reader of one snapshot never pairs a status with another server's target, even while
    /// a reload changes the server list (`menu.rowsOf`).
    target: ?[]const u8 = null,
    state: State,
    version: ?[]const u8 = null,
    tools: usize = 0,
    /// fx accepted a tool list of this server at least once, so `tools` counts a list the server sent, also while
    /// the server is idle (`engine.Status.tools_known`). Not `tools > 0`: a server can list no tools.
    tools_known: bool = false,
    last_error: ?[]const u8 = null,
    /// Why fx refused the last tool list the server answered, in the words of `mcp.tools.Refusal`, which may name
    /// the HTTP status fx read: set only for a server that is `ready`. It is no failure of the server, so
    /// `last_error` stays empty. An older accepted list is still served: `tools` counts it. The engine only lends
    /// the words, so `publish` copies them into the snapshot and `statusesNow` copies them into each caller's
    /// allocator, like the other strings.
    tools_error: ?[]const u8 = null,
    /// The HTTP status behind `tools_error` when its words say the server is temporarily unavailable (429, 503), else
    /// 0: `fx mcp show` and the `/mcp` screen say "unavailable (HTTP n)" for it. A number, so every copy carries it.
    tools_unavailable: u16 = 0,
    /// A `ready` server's first tool list is on its way: `tools` says 0 only because none came yet. The `/mcp` menu
    /// shows its row as loading.
    tools_pending: bool = false,
    /// How many tools of the list fx left out of what the model gets, by reason, for a server that is `ready`: the ones
    /// the engine skipped (`mcp.tools.Store.addPage`) and the ones the host's reading refuses (`dropped_tools`). Plain
    /// counts, so every copy of a `Status` carries them as it is.
    dropped: mcp.tools.Dropped = .{},
    needs_login: bool = false,
    signed_in: bool = false,
    /// A login is under way: from `/mcp login` until it signs in, fails,
    /// or expires, through the requests before its address comes, and the
    /// request that checks the new login.
    signing_in: bool = false,
    /// Why the server needs a login, once it does. Its words come from
    /// `login_words`; `last_error` holds them for a refused login.
    reason: login_words.Reason = .{},
    /// The variable a `missing_env` or `invalid_env` server names.
    missing: ?[]const u8 = null,
    /// What the server told fx to tell the model about it.
    instructions: ?[]const u8 = null,
    /// The key the shared owner runs this server under; null for a server
    /// that runs in this session.
    share_key: ?share_key.Key = null,
    /// An attempt since fx loaded the server's config failed and none made it ready, and fx waits to try again or
    /// tries again now (`noteKeepsFailing`). The status line names it (`status_words.attention`).
    keeps_failing: bool = false,
    /// An idle stdio server whose command names no program fx can find (`command_check.zig`), so the start it waits
    /// for would fail. Read from the file system after the first frame (`Runtime.checkCommands`); a start says how
    /// it went in its own words instead. The status line names it (`status_words.attention`).
    command_missing: bool = false,
};

/// What a server's attempts since fx loaded its config did.
const Attempts = struct { failed: bool = false, ready: bool = false };

/// Notes the server's engine phase at a publish, and says whether the server keeps failing: an attempt failed,
/// none made it ready, and fx waits to try again or tries again now, so the status line stays steady from one
/// attempt to the next. A server that was ready and went down reconnects without the note, and an engine that
/// gave up says `failed`. A publish sees every phase: each pass of the owner loop publishes, and a backoff lasts at
/// least a second (`request.reconnectDelay`).
fn noteKeepsFailing(attempts: *Attempts, phase: engine.Phase) bool {
    switch (phase) {
        .ready => attempts.ready = true,
        // A server first seen failed, as when this session joins a shared owner that gave up on it, has failed
        // attempts too, so the try a call starts again keeps the note.
        .backoff, .failed => attempts.failed = true,
        .idle, .connecting => {},
    }
    const trying = phase == .backoff or phase == .connecting;
    return trying and attempts.failed and !attempts.ready;
}

pub const Tool = struct { name: []const u8, raw: []const u8 };

/// How a logout ended.
pub const Logout = struct {
    /// Why the saved login couldn't be removed, if it couldn't: this fx is
    /// signed out, but every other fx, and the next one, still has it.
    kept: ?anyerror = null,
    revocation: Revocation = .none,
    /// An `.unconfirmed` revocation is kept, and fx sends it again later
    /// (`kept_sign_outs.zig`).
    retry_later: bool = false,

    /// What the server did with the login's tokens.
    pub const Revocation = enum {
        /// No revocation went out, as when its authorization server takes
        /// none: the tokens stay valid there until they expire.
        none,
        /// The server answered the revocation with a 2xx, so the tokens no
        /// longer work there (RFC 7009 section 2.2).
        confirmed,
        /// It answered otherwise, not within `revoke_wait_ms`, or the
        /// request couldn't be sent: the tokens may still work there.
        unconfirmed,
    };
};

/// What fx already holds of a server's tool list (`Runtime.knownTools`).
const KnownTools = union(enum) {
    /// fx holds no list for the server.
    none,
    /// The server needs a login, so the list fx holds may be one a login it
    /// no longer has could see.
    needs_login,
    /// The names in the list fx holds, but none fx leaves out of the catalog
    /// (`dropped_tools.read`).
    names: []const []const u8,
};

pub const ToolsResult = union(enum) {
    tools: []Tool,
    needs_login,
    /// The server could not list its tools; the reason.
    failed: []const u8,
    unknown_server,
};

pub const CallResult = union(enum) {
    result: struct { content: []const u8, structured: ?[]const u8, is_error: bool },
    /// The server answered with a protocol error; `message` is a JSON string literal.
    /// `data` is what the server gave to explain it, as JSON text bounded by
    /// `data_cap`; null when it gave none, gave null, or the error is a -32042.
    failure: struct { code: i64, message: []const u8, data: ?[]const u8 = null },
    /// The call ended without an answer. `why`: the server's failure, when
    /// the call ended because its start failed. `too_large`: the server
    /// answered with more than fx reads in one message, so fx kept none of
    /// it, and restarted a stdio server or dropped an HTTP reply.
    ended: struct { outcome: engine.Outcome, maybe_ran: bool, timed_out: bool, why: ?[]const u8 = null, too_large: ?TooLarge = null },
    unknown_server,

    /// What fx did with a reply larger than it reads in one message.
    pub const TooLarge = enum { restarted, dropped };
};

/// A question an MCP server asks during a call, for fx's question UI.
pub const Question = struct {
    server: []const u8,
    /// MCP's `inputRequests` object: each key with its `elicitation/create`
    /// request. Empty for a 2026 round, which gives `requests`.
    input_requests_json: []const u8,
    /// A 2026 round's requests as the engine read them, in order: slices of the
    /// server's own bytes, valid while the question is asked.
    requests: []const core_mrtr.RawRequest = &.{},
    /// The version the server speaks, which decides how a form's schema reads.
    version: ?[]const u8,
    /// Set while the user waits for a 2025 server to complete the URLs they
    /// opened: the owner completes it, and the question closes.
    url_wait: ?*const tool_mcp_runtime.LegacyUrlCompletionSignal = null,
};

/// Asks a call's questions on the caller's thread. Returns the
/// `inputResponses` object in `alloc`, or null to decline.
pub const Asker = struct {
    context: *anyopaque,
    ask: *const fn (context: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8,
};

pub const Notice = union(enum) {
    /// The URL to sign in at; opened in the browser when the login asked for that.
    authorize: struct { server: []const u8, url: []const u8 },
    signed_in: []const u8,
    /// The login is new and kept, but the request that checks it didn't show
    /// whether the server takes the token (no answer, a 5xx, a 403 that isn't a
    /// step-up): a failure that isn't a refusal.
    signed_in_unchecked: []const u8,
    sign_in_failed: struct { server: []const u8, reason: []const u8 },
    needs_login: []const u8,
    /// A login this process held dropped (`login_words.Reason.Kind.dropped`): sent once, after
    /// `needs_login`, so the shell says so once. `reason` borrows the runtime for the call.
    login_dropped: struct { server: []const u8, reason: login_words.Reason },
    /// A new login couldn't be saved: it works in this process only.
    not_saved: struct { server: []const u8, reason: []const u8 },
    /// A listed tool got no name, because the name fx would give it is another
    /// tool's or a built-in's (`tool_names.Registry.name`), so the model can't
    /// use it. Sent once per tool, on the thread that loaded the list.
    tool_left_out: struct { server: []const u8, tool: []const u8 },
};

/// Called on the owner thread, but `tool_left_out` on the thread that loaded
/// the list, so a sink locks what it keeps; the slices in a notice are valid
/// for the call.
pub const Notify = struct {
    context: *anyopaque,
    notice: *const fn (context: *anyopaque, notice: Notice) void,
};

// libfx and stable builds have no mods. Every `struct {}` is its own type, so the stub is named
// once and every signature that passes a mod pin set or the mods root uses it.
const LibfxNone = struct {};
pub const ModPinsArg = if (!mods_included) LibfxNone else ?*mods.ModPins;
pub const ModsRootArg = if (!mods_included) LibfxNone else ?[]const u8;

pub const Options = struct {
    client_version: []const u8,
    /// Where sign-in credentials are kept. `.detect` names the home whose
    /// store the owner thread picks lazily with `credentials.Store.detect`
    /// when an HTTP server needs it, so `start` never waits for the Keychain
    /// and stdio-only configs never touch it.
    credentials: union(enum) { detect: []const u8, store: credentials.Store },
    /// The workspace whose `.mcp.json` servers keep their own logins.
    workspace_root: []const u8 = "",
    notify: ?Notify = null,
    /// The questions fx's UI on this surface can ask, declared to servers so
    /// they only ask those.
    questions: elicitation.Capabilities = .{},
    /// Where a 2025 server's URL completions go: ACP sends the editor
    /// `elicitation/complete`.
    url_completions: ?tool_mcp_runtime.LegacyUrlCompletionSink = null,
    /// The surface takes slash commands, as fx's shell does, so the model
    /// tells the user to sign in with `/mcp login NAME`, not in a terminal.
    slash_commands: bool = false,
    /// How long a server may hold nothing before it stops; 0 never.
    idle_ms: u32 = 0,
    /// Sharing MCP servers with other fx sessions through one owner process.
    /// Null runs every server here, as before.
    share: ?Share = null,
    /// Enabled mod pins held by the runtime while loaded or serving (`tests/tla/mods/ModServe.tla` ServersPinned).
    mod_pins: ModPinsArg = if (!mods_included) .{} else null,
    mods_root: ModsRootArg = if (!mods_included) .{} else null,
    /// The absolute folder that keeps each server's tool names from the last list fx got
    /// (`saved_tool_names.zig`), so the next launch's toolbox menu names them before the server runs.
    /// Null keeps none.
    tool_names_dir: ?[]const u8 = null,
};

/// Where this session's shared servers come from.
pub const Share = struct {
    /// The profile's folder: `~/.fx`, or `$FX_HOME`.
    fx_home: []const u8,
    /// Whether this session may start an owner; a test serves one instead.
    spawn_owner: bool = true,
};

/// The gate's limits for an idle limit: a server quiet for that long has
/// stayed up, so a limit below `stable_ms` lowers it too, and an idle stop
/// never waits on it (`tests/tla/mcp/Engine.tla` IdleFire).
pub const Error = Allocator.Error || error{
    UnknownServer,
    /// Only HTTP servers sign in.
    NotHttp,
    /// The server is held back; its status says why.
    Held,
    /// No login is waiting for the browser.
    NotSigningIn,
    /// The runtime is stopping.
    Stopped,
    /// The caller's cancel flag ended the request.
    Cancelled,
    /// The terminal the question was asked on hung up.
    TerminalHungUp,
    /// The engine refused the request; the trace says why.
    Failed,
    /// The server already runs as many calls as its engine takes at once, so
    /// the call was not sent and can go again once one ends.
    ServerFull,
    /// The saved sign-ins can't be read, damaged or saved by a newer fx, so a
    /// sign-in or sign-out changes nothing.
    CredentialStoreUnreadable,
    /// Another program holds the sign-in's fixed callback port.
    CallbackPortInUse,
};

/// A logout waiting for its revocation's answer.
const PendingLogout = struct {
    server: usize,
    request: *Request,
    deadline_ms: i64,
    /// The kept sign-out whose revocation this waits for: forgotten once the
    /// server confirms it, else it stays kept for a later retry
    /// (`kept_sign_outs.zig`).
    kept: ?KeptSignOut = null,
};

/// A sign-out a logout kept before it sent its revocation, with this fx's
/// lease on it (`kept_sign_outs.keep`).
const KeptSignOut = struct {
    /// Owned by the runtime's allocator; free it with `deinit`.
    token: []u8,
    lease: kept_sign_outs.Lease,

    fn deinit(k: KeptSignOut, gpa: Allocator) void {
        secret.zeroAndFree(gpa, k.token);
    }
};

const Request = struct {
    observation: ?observation.McpCall = null,
    kind: Kind,
    /// Results are allocated with it; the caller doesn't use it while waiting.
    alloc: Allocator,
    done: std.Io.Event = .unset,
    result: Outcome = .none,
    /// Freed by the owner once handled; set for requests the owner posts itself.
    owned: bool = false,
    /// The browser's address a login task posted, until a login takes it.
    owned_url: ?[]u8 = null,
    /// A call's way to ask the user, on the caller's thread.
    asker: ?Asker = null,
    /// Where the call's progress notes go, on the caller's thread.
    progress: ?mcp_contract.ProgressSink = null,
    /// The latest note the owner left for the caller; its message is r.gpa's.
    note: ?mcp_contract.Progress = null,
    /// Guarded by `Runtime.mutex`: a question waiting for the caller to ask.
    question: ?Pending = null,
    /// Set by the owner before a logout ends: why the saved login stayed.
    logout_kept: ?anyerror = null,
    /// Set by the owner before a logout ends: what the server did with the
    /// revocation.
    logout_revocation: Logout.Revocation = .none,
    /// Set by the owner before a logout ends: its `Logout.retry_later`.
    logout_retry_later: bool = false,
    /// Set by the caller of `logout`: what a refused revocation does with its
    /// kept sign-out's lease.
    logout_failed_lease: kept_sign_outs.FailedLease = .hold,
    /// Owner thread only: fx declined the server's question, so the call's
    /// cancellation is fx's answer, not the user's.
    declined: bool = false,
    /// Owner thread only: the URLs a 2025 server's -32042 answer listed,
    /// held with the call while the user opens them and the server
    /// completes them (`tests/tla/mcp_host/UrlRetry.tla`).
    urls: std.ArrayList(UrlNeed) = .empty,
    url_phase: enum { none, consent, waiting } = .none,
    url_server: usize = 0,
    /// The -32042 answer: the call's result unless it is called again.
    url_failure: ?CallResult = null,
    /// Closes the waiting question: the owner sets it, the caller reads it.
    url_signal: tool_mcp_runtime.LegacyUrlCompletionSignal = .{},

    const Kind = union(enum) {
        tools: []const u8,
        /// Starts a server's tool list without anyone waiting for it. The
        /// name is one of `servers()`, which outlive the runtime.
        need: []const u8,
        /// Starts the tool list of every server whose tool names fx holds
        /// none of (`prepareUnlisted`), without anyone waiting for it.
        need_unlisted,
        /// Reads whether each stdio server's command names a program
        /// (`checkCommands`). It starts no process.
        check_commands,
        /// The tools of a server's list fx already holds. It never starts the
        /// server or asks it for its list.
        known_tools: []const u8,
        call: struct { server: []const u8, tool: []const u8, arguments: ?[]const u8 },
        cancel: *Request,
        login: struct { server: []const u8, open_browser: bool },
        finish_login: struct { server: []const u8, url: []const u8 },
        logout: []const u8,
        /// Servers that need a login take one another fx saved since.
        pick_up,
        /// What the user answered, posted by the caller that asked. `hung_up`:
        /// the terminal hung up at this question, so the answer is the null one.
        answer: struct { pending: Pending, json: ?[]u8, hung_up: bool = false },
        /// The config changed: see `reload`.
        reload: struct {
            configs: []const mcp_contract.McpServerConfig,
            inherited: *const std.process.Environ.Map,
            mod_pins: ModPinsArg = if (!mods_included) .{} else null,
            mods_root: ModsRootArg = if (!mods_included) .{} else null,
        },

        /// Whether handling it could start a server.
        fn mayStart(k: Kind) bool {
            return switch (k) {
                .tools, .need, .need_unlisted, .call, .login, .finish_login, .pick_up => true,
                .known_tools, .check_commands, .cancel, .logout, .answer, .reload => false,
            };
        }

        /// The server it could start, if one.
        fn starts(k: Kind) ?[]const u8 {
            return switch (k) {
                .tools => |name| name,
                .need => |name| name,
                .call => |c| c.server,
                .login => |l| l.server,
                .finish_login => |f| f.server,
                .known_tools, .need_unlisted, .check_commands, .pick_up, .cancel, .logout, .answer, .reload => null,
            };
        }
    };

    const Outcome = union(enum) {
        none,
        ok,
        failed: Error,
        tools: ToolsResult,
        known: KnownTools,
        call: CallResult,
        reloaded: Reloaded,
    };
};

/// A question the owner hands a calling thread, with what it takes to
/// answer it. Owned by the runtime's allocator.
const Pending = struct {
    /// The server's name, which outlives the runtime, so the calling thread
    /// reads it without the owner.
    name: []const u8,
    /// Which run of that server asked (`Runtime.ids`): an answer to a server
    /// a reload replaced reaches no one.
    server: u64,
    json: []u8,
    version: ?[]u8,
    reply: union(enum) {
        /// 2026: the call's input requests, answered in this order. The slices
        /// point into `bytes`, a copy of what the engine read.
        input: struct { call: engine.Handle, requests: []core_mrtr.RawRequest, bytes: []u8 },
        /// 2025: the server's elicitation, by slot and number, so an answer
        /// to one it withdrew never reaches the next in that slot.
        elicit: mcp.core.elicitation.Id,
        /// 2025: whether the user opens a held call's URLs.
        url_consent: *Request,
        /// 2025: the user's choice while the server completes them.
        url_wait: *Request,
    },

    fn deinit(p: *Pending, gpa: Allocator) void {
        gpa.free(p.json);
        if (p.version) |v| gpa.free(v);
        switch (p.reply) {
            .input => |input| {
                gpa.free(input.requests);
                gpa.free(input.bytes);
            },
            .elicit, .url_consent, .url_wait => {},
        }
        p.* = undefined;
    }
};

/// A URL a call's -32042 answer listed. `params` is the runtime allocator's.
const UrlNeed = struct {
    id: mcp.core.elicitation.Id,
    params: []u8,
    seen: bool = false,
    /// Its slot went to another question, or the server withdrew it, so no
    /// completion of it can come.
    dropped: bool = false,
};

const url_elicitation_required: i64 = -32042;

const Login = struct {
    runtime: *Runtime,
    /// Its server's index, which a reload moves; owner thread only.
    server: usize,
    /// Its server's name, which outlives the runtime, for the login task.
    name: []const u8,
    listener: loopback.Listener,
    group: std.Io.Group = .init,
    deadline_ms: i64,
    open_browser: bool,
    /// The address the browser came back to, kept until the login ends:
    /// The engine reads the code in it when it redeems it.
    callback: ?[]u8 = null,
    /// The authorization address, once the engine made it, for a login
    /// asked for again: it shows the same one.
    url: ?[]u8 = null,
    /// The token exchange is done and the engine holds the new tokens, unsaved.
    /// The login waits for the server's answer to a request with them
    /// (`concludeSignIn`), and `deadline_ms` is that wait's end.
    confirming: bool = false,
};

/// How a sign-in ends once its tokens are held: the server took them, it
/// couldn't be asked (a failure that isn't a refusal), or it refused them.
const SignInEnd = union(enum) { accepted, unchecked, refused: login_words.Reason };

/// What a `reload` did.
pub const Reloaded = struct {
    /// Per server in the new `servers()`: it kept running as it was, so what
    /// it listed still holds.
    kept: []const bool,
    /// A server that ran before was removed, held back, or replaced by one
    /// of the same name.
    dropped: bool,
};

pub const Runtime = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    /// Lives until `deinit`: every server list a reload makes stays, since
    /// other threads may still read the one they had. Only the list and its
    /// changed strings are kept; the rest of a config goes once the engine
    /// copied it. Over `arena_wiping`: the engine configs kept here hold a
    /// server's headers and client secret.
    arena: std.heap.ArenaAllocator,
    /// `gpa`, wiping each block of `arena` before it goes back (`RULES.md` R4.8).
    arena_wiping: secret.Wiping,
    /// Replaced by `reload` on the owner thread under `mutex`; other threads
    /// read it under `mutex` (`servers`).
    resolved: config.Resolved,
    engine: engine.Engine,
    /// Owner thread only: this session's shared servers and their owner
    /// connection (`shared_servers.zig`); null runs every server here.
    shared: ?shared_servers.Shared = null,
    /// The profile folder of the shared owner this session joins, set once in
    /// `init` and never changed, so any thread may read it (`shareHome`).
    share_home: ?[]const u8 = null,
    /// Per server in `resolved.servers`; owner thread only. `gpa`'s, as are
    /// `ids` and `tools_epochs`, each replaced by a reload.
    flags: []Flags,
    /// Per server in `resolved.servers`: which run of it this is, new for
    /// each server a reload adds or replaces. Owner thread only.
    ids: []u64,
    next_id: u64 = 1,
    /// Each server's count of `tools_stale` events, so the catalog can tell
    /// a list it holds from one the server may have changed since. Apart
    /// from `flags`, which a sign-in or sign-out resets, so a count never
    /// comes back to a value the catalog already saw. Replaced with
    /// `resolved`.
    tools_epochs: []std.atomic.Value(u64),
    /// Owner thread only: `checkCommands` ran, so a reload checks the
    /// commands of the config it takes too.
    commands_checked: bool = false,
    /// Owner thread only: the last `drain` held a request, for a retired runtime's servers or for a server a
    /// reload dropped, so the owner looks again soon.
    holding: bool = false,
    thread: ?std.Thread = null,
    /// Set by `retire`; read by the owner thread.
    retired: std.atomic.Value(bool) = .init(false),

    mutex: std.Io.Mutex = .init,
    /// Guarded by `mutex`.
    queue: std.ArrayList(*Request) = .empty,
    /// Guarded by `mutex`.
    stopping: bool = false,
    /// Callers inside `submit` or `statuses`; `deinit` waits for none, so a
    /// call that is still waiting when it starts can return safely.
    active: std.atomic.Value(u32) = .init(0),
    /// Guarded by `mutex`: the latest statuses, in `snapshot_arena`.
    snapshot: []Status = &.{},
    snapshot_arena: std.heap.ArenaAllocator,
    /// Set once the owner gave the servers their saved credentials and
    /// published that, so `statuses` never reports a premature signed_in.
    credentials_restored: std.Io.Event = .unset,
    /// Owner thread only: why the last read of the store of saved logins that
    /// gave a server no login failed. Which servers haven't read their login
    /// since is each one's `Flags.unread`; this is only the words for them.
    store_unread: ?anyerror = null,

    /// Owner thread only.
    calls: std.AutoHashMapUnmanaged(engine.Handle, *Request) = .empty,
    tool_waiters: std.ArrayList(struct { server: usize, request: *Request }) = .empty,
    logins: std.ArrayList(*Login) = .empty,
    /// 2025 URL questions the client was shown, by server and slot, with the
    /// server's elicitation id, until the server completes or withdraws them.
    url_questions: std.ArrayList(struct { server: usize, slot: u8, id: []u8 }) = .empty,
    /// URLs a -32042 answer listed, until that call's `.called` takes them.
    required: std.ArrayList(struct { server: usize, need: UrlNeed }) = .empty,
    /// Calls held for their URLs after a -32042 answer.
    held: std.ArrayList(*Request) = .empty,
    /// Logouts waiting for their revocation's answer.
    logouts: std.ArrayList(PendingLogout) = .empty,
    refreshes: std.ArrayList(Refresh) = .empty,
    /// Finished requests, woken only once the snapshot that follows them is
    /// published, so a caller never reads a status older than its result.
    finished: std.ArrayList(*Request) = .empty,
    /// Owner thread only: pins held per mod version while in the loaded list or
    /// serving a live/retired slot (`tests/tla/mods/ModServe.tla` ServersPinned).
    pin_tracker: PinTracker = .{},

    const PinTracker = if (!mods_included) struct {
        fn deinit(_: *@This(), _: Allocator) void {}
        fn releaseAll(_: *@This(), _: Allocator, _: bool) void {}
        fn onSlotDestroyed(_: *@This(), _: Allocator, _: u64) void {}
        fn prepare(_: *@This(), _: Allocator, _: std.Io, _: ModPinsArg, _: ModsRootArg, _: []mcp.engine.Config, _: []const usize, _: []const config.Server, _: ?*const mcp.engine.Engine) !void {}
        fn rollback(_: *@This(), _: Allocator) void {}
        fn commit(_: *@This(), _: Allocator, _: ModPinsArg) void {}
        fn awaitCleanups(_: *@This(), _: std.Io) void {}
    } else struct {
        io: std.Io = undefined,
        /// The store cleanups `sweepUnused` started, which `awaitCleanups` awaits.
        cleanups: std.Io.Group = .init,
        mods_root: ?[]u8 = null,
        held_versions: std.ArrayList(HeldVersion) = .empty,
        slot_tags: std.ArrayList(SlotTag) = .empty,
        next_tag: u64 = 1,
        staged_tags_start: usize = 0,
        staged_root: ?[]u8 = null,

        const HeldVersion = struct {
            pin: mods.Pin,
            in_list: bool = false,
            slots: usize = 0,
        };

        const SlotTag = struct {
            tag: u64,
            mod_name: []u8,
            token: [mods.pins.token_hex_bytes]u8,
        };

        fn deinit(pt: *@This(), gpa: Allocator) void {
            pt.rollback(gpa);
            for (pt.slot_tags.items) |st| gpa.free(st.mod_name);
            pt.slot_tags.deinit(gpa);
            for (pt.held_versions.items) |*hv| hv.pin.release(gpa, pt.io);
            pt.held_versions.deinit(gpa);
            if (pt.mods_root) |root| gpa.free(root);
            pt.* = .{};
        }

        fn releaseAll(pt: *@This(), gpa: Allocator, collect: bool) void {
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            pt.sweepUnused(gpa, collect);
        }

        fn prepare(
            pt: *@This(),
            gpa: Allocator,
            io: std.Io,
            next_pins_opt: ?*mods.ModPins,
            next_mods_root: ?[]const u8,
            local_configs: []mcp.engine.Config,
            local_servers: []const usize,
            resolved_servers: []const config.Server,
            existing_engine: ?*const mcp.engine.Engine,
        ) Allocator.Error!void {
            pt.io = io;
            pt.staged_tags_start = pt.slot_tags.items.len;
            errdefer pt.rollback(gpa);

            if (next_mods_root) |root| {
                if (pt.mods_root == null or !std.mem.eql(u8, pt.mods_root.?, root)) {
                    pt.staged_root = try gpa.dupe(u8, root);
                }
            }

            if (next_pins_opt) |np| {
                try pt.held_versions.ensureUnusedCapacity(gpa, np.pins.len);
                for (local_configs, local_servers) |*c, j| {
                    if (resolved_servers[j].source != .mod or c.transport != .stdio) continue;
                    if (existing_engine) |eng| if (eng.keeps(c.*)) continue;
                    const mod_name = resolved_servers[j].mod_name orelse continue;
                    const pin_entry = for (np.pins) |p| {
                        if (std.mem.eql(u8, p.name, mod_name)) break p;
                    } else continue;
                    const tag = pt.next_tag;
                    const owned_name = try gpa.dupe(u8, mod_name);
                    errdefer gpa.free(owned_name);
                    try pt.slot_tags.append(gpa, .{
                        .tag = tag,
                        .mod_name = owned_name,
                        .token = pin_entry.token,
                    });
                    c.host_tag = tag;
                    pt.next_tag += 1;
                }
            }
        }

        fn rollback(pt: *@This(), gpa: Allocator) void {
            if (pt.staged_root) |root| {
                gpa.free(root);
                pt.staged_root = null;
            }
            while (pt.slot_tags.items.len > pt.staged_tags_start) {
                const st = pt.slot_tags.pop().?;
                gpa.free(st.mod_name);
            }
        }

        fn commit(pt: *@This(), gpa: Allocator, next_pins_opt: ?*mods.ModPins) void {
            if (pt.staged_root) |root| {
                if (pt.mods_root) |old| gpa.free(old);
                pt.mods_root = root;
                pt.staged_root = null;
            }
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            if (next_pins_opt) |np| {
                for (np.pins) |*p| {
                    if (pt.findHeld(p.name, &p.token)) |hv| {
                        hv.in_list = true;
                        p.release(gpa, np.io);
                    } else {
                        pt.held_versions.appendAssumeCapacity(.{
                            .pin = p.*,
                            .in_list = true,
                            .slots = 0,
                        });
                    }
                }
                if (np.pins.len > 0) gpa.free(np.pins);
                for (np.problems) |msg| gpa.free(msg);
                if (np.problems.len > 0) gpa.free(np.problems);
                if (np.resolved_root) |rr| gpa.free(rr);
                np.* = .{};
            }
            for (pt.slot_tags.items[pt.staged_tags_start..]) |st| {
                if (pt.findHeld(st.mod_name, &st.token)) |hv| hv.slots += 1;
            }
            pt.staged_tags_start = pt.slot_tags.items.len;
            pt.sweepUnused(gpa, true);
        }

        /// Releases a version's pin only when its last slot is destroyed and the
        /// active list no longer pins it (`tests/tla/mods/ModServe.tla` ServersPinned).
        fn onSlotDestroyed(pt: *@This(), gpa: Allocator, tag: u64) void {
            if (tag == 0) return;
            const idx = for (pt.slot_tags.items, 0..) |st, i| {
                if (st.tag == tag) break i;
            } else return;
            const st = pt.slot_tags.swapRemove(idx);
            defer gpa.free(st.mod_name);
            if (pt.findHeld(st.mod_name, &st.token)) |hv| {
                if (hv.slots > 0) hv.slots -= 1;
            }
            pt.sweepUnused(gpa, true);
        }

        fn findHeld(pt: *@This(), mod_name: []const u8, token: *const [mods.pins.token_hex_bytes]u8) ?*HeldVersion {
            for (pt.held_versions.items) |*hv| {
                if (std.mem.eql(u8, hv.pin.name, mod_name) and std.mem.eql(u8, &hv.pin.token, token)) return hv;
            }
            return null;
        }

        fn sweepUnused(pt: *@This(), gpa: Allocator, collect: bool) void {
            const bg_alloc = std.heap.c_allocator;
            var names: std.ArrayList([]u8) = .empty;
            var cleanup_ok = collect and pt.mods_root != null;

            var i: usize = 0;
            while (i < pt.held_versions.items.len) {
                const hv = &pt.held_versions.items[i];
                if (hv.in_list or hv.slots > 0) {
                    i += 1;
                    continue;
                }
                var removed = pt.held_versions.swapRemove(i);
                if (cleanup_ok) {
                    const seen = for (names.items) |existing| {
                        if (std.mem.eql(u8, existing, removed.pin.name)) break true;
                    } else false;
                    if (!seen) {
                        if (bg_alloc.dupe(u8, removed.pin.name)) |name_copy| {
                            names.append(bg_alloc, name_copy) catch {
                                bg_alloc.free(name_copy);
                                cleanup_ok = false;
                            };
                        } else |_| {
                            cleanup_ok = false;
                        }
                    }
                }
                removed.pin.release(gpa, pt.io);
            }

            if (!cleanup_ok or names.items.len == 0) {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                if (collect and pt.mods_root != null and !cleanup_ok) {
                    debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                }
                return;
            }
            const root_copy = bg_alloc.dupe(u8, pt.mods_root.?) catch {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            const owned_names = names.toOwnedSlice(bg_alloc) catch {
                bg_alloc.free(root_copy);
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            mods.mod_pins.collectInGroup(&pt.cleanups, pt.io, bg_alloc, root_copy, owned_names, mods.realModPinsOps());
        }

        /// Waits until every store cleanup `sweepUnused` started has ended. Each waits on another fx's store
        /// lock at most `mods.default_lock_deadline_ms` for each mod it collects.
        fn awaitCleanups(pt: *@This(), io: std.Io) void {
            // A cancel of the caller still waits for every task (`std.Io.Group.await`), so none runs after this, and
            // stays requested for the caller.
            pt.cleanups.await(io) catch |err| switch (err) {
                error.Canceled => io.recancel(),
            };
        }
    };

    const Flags = struct {
        needs_login: bool = false,
        /// The command check found no program for the server's command, and no start was seen since
        /// (`Status.command_missing`).
        command_missing: bool = false,
        signed_in: bool = false,
        /// The last saved credential this server had or tried, so a stale
        /// one isn't taken twice.
        tried: ?[32]u8 = null,
        /// The saved credential a sign-in replaced while that sign-in's save failed: the one this
        /// server had or tried before it, or the one an earlier such sign-in replaced. The store
        /// may still hold it, and a refresh takes it as no newer login; once it is gone, another
        /// fx logged out of it, and the refresh signs out (`tests/tla/mcp_host/SharedLogins.tla`
        /// `seen`, LogoutStays).
        replaced: ?[32]u8 = null,
        /// A save failed, and the user heard so.
        not_saved: bool = false,
        /// Its tools were asked for again with a login read after a 401, so
        /// the listing that 401 ended answers no waits; the next one does.
        relisting: bool = false,
        /// Why the server needs a login, while `needs_login`.
        login: login_words.Held = .{},
        /// `login` is a drop's reason read from another fx's record, and the server's newest
        /// sign-in event names it already (`sayDropReason`). A refusal that names no reason of
        /// its own then adds no event, so `/trace` names the drop once.
        reason_recorded: bool = false,
        /// This server's own read of its saved login failed (at the start, or when a reload
        /// added it), and no read of it has worked since: a login it hasn't seen may be saved.
        /// Until one works, a refusal reads the store again before it asks for a login, and the
        /// status says the store can't be read. Another server's read says nothing of this one's.
        unread: bool = false,
        /// When a new login of this server was refused, so the saved login the host takes back
        /// next is the one it had before, not a sign-in. Only the moments after the refusal count:
        /// see `refusalRecent`.
        refused_new_ms: ?i64 = null,
        /// What `dropped_tools` made of the list whose `fingerprint` is `dropped_key`, so a list is read once and
        /// not at every status snapshot.
        read_here: dropped_tools.Reading = .{},
        dropped_key: ?u64 = null,
        /// The `fingerprint` of the list whose tool names need no write (`keepToolNames`): the list fx last kept
        /// on disk, or the one the server held when its login ended, whose names went with that login
        /// (`forgetToolNames`). A login changes no list, so `setLoginFlags` keeps it.
        names_settled: ?u64 = null,
        /// What the attempts since fx loaded the server's config did. A reload keeps it only for a server whose
        /// config did not change, so an added or changed server starts over.
        attempts: Attempts = .{},
    };

    /// A refresh the engine said was due: waiting for its login's refresh lock,
    /// or holding it until the refresh ends.
    const Refresh = struct {
        server: usize,
        lock: ?credentials.Store.Locked = null,
        sent: bool = false,
        /// When it began waiting for the refresh lock, on the awake clock.
        started_ms: i64,
    };

    /// Starts the engine with `configs` (from `loadNativeConfigs`) and its
    /// owner thread. `configs` and `inherited` are read only during the call.
    /// `gpa` must be thread-safe, and `r` must not move until `deinit`: the
    /// engine and login tasks point at it. Nothing connects until a server
    /// is needed, and saved credentials are read on the owner thread, so
    /// this never waits for the Keychain.
    pub fn start(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
    ) !void {
        return r.startOwner(gpa, io, configs, inherited, options, true);
    }

    /// `start`, and with `owner_thread` false the owner thread is left unstarted, so a test can run the
    /// owner's steps itself, one at a time, and `deinit` ends it.
    fn startOwner(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
        comptime owner_thread: bool,
    ) !void {
        r.* = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .arena = undefined,
            .arena_wiping = .init(gpa),
            .resolved = undefined,
            .engine = undefined,
            .flags = &.{},
            .ids = &.{},
            .tools_epochs = &.{},
            .snapshot_arena = .init(gpa),
        };
        r.arena = .init(r.arena_wiping.allocator());
        errdefer r.arena.deinit();
        errdefer r.snapshot_arena.deinit();
        const arena = r.arena.allocator();
        r.options.workspace_root = try arena.dupe(u8, options.workspace_root);
        r.options.credentials = switch (options.credentials) {
            .detect => |home| .{ .detect = try arena.dupe(u8, home) },
            .store => |store| .{ .store = .{
                .home = try arena.dupe(u8, store.home),
                .backend = store.backend,
            } },
        };
        // The resolved configs hold each server's headers, such as a bearer
        // token from the environment.
        var scratch_wiping: secret.Wiping = .init(gpa);
        var scratch: std.heap.ArenaAllocator = .init(scratch_wiping.allocator());
        defer scratch.deinit();
        const resolved = try config.resolve(scratch.allocator(), configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = resolved.servers.len;
        const routing = r.options.share != null;
        // With sharing, the runtime keeps every engine config: a shared
        // server registers it with the owner, and one that cannot share runs
        // from it here.
        const kept_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, resolved.engine) else try arena.alloc(mcp.engine.Config, 0);
        r.resolved = .{ .servers = try config.keepServers(arena, resolved.servers, &.{}), .shared = try arena.dupe(bool, resolved.shared), .engine = &.{}, .engine_server = &.{} };
        r.flags = try gpa.alloc(Flags, n);
        errdefer gpa.free(r.flags);
        for (r.flags) |*f| f.* = .{};
        r.ids = try gpa.alloc(u64, n);
        errdefer gpa.free(r.ids);
        for (r.ids) |*id| id.* = r.newId();
        r.tools_epochs = try gpa.alloc(std.atomic.Value(u64), n);
        errdefer gpa.free(r.tools_epochs);
        for (r.tools_epochs) |*e| e.* = .init(0);
        // A shared server registers its config with the owner, which runs it.
        // No owner at all leaves every server running here, as before.
        if (options.tool_names_dir) |dir| r.options.tool_names_dir = try arena.dupe(u8, dir);
        if (r.options.share) |share| {
            // The runtime keeps its copy of the folder: the caller's string
            // is only read while this returns.
            r.options.share = .{ .fx_home = try arena.dupe(u8, share.fx_home), .spawn_owner = share.spawn_owner };
            r.shared = shared_servers.Shared.init(.{
                .io = io,
                .gpa = gpa,
                .fx_home = r.options.share.?.fx_home,
                .spawn_owner = share.spawn_owner,
                .ask_form = options.questions.form,
                .ask_url = options.questions.url,
                .wake = .{ .context = r, .wake = wakeEngine },
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP servers run in this session reason={s}", .{@errorName(err)});
                break :blk null;
            };
            if (r.shared != null) r.share_home = r.options.share.?.fx_home;
        }
        errdefer if (r.shared) |*s| s.deinit();
        if (r.shared) |*s| for (kept_engine, resolved.engine_server) |c, i| {
            if (!resolved.shared[i]) continue;
            try s.add(r.resolved.servers[i].name, c);
        };
        // The engine copies what it keeps, so the rest of the config goes. A
        // shared server stays out of it, and its config is kept until a
        // reload moves it in.
        var local_engine: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_engine.deinit(scratch.allocator());
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(scratch.allocator());
        if (routing) {
            const on_owner = r.shared != null;
            for (kept_engine, resolved.engine_server) |c, i| {
                if (on_owner and resolved.shared[i]) continue;
                try local_engine.append(scratch.allocator(), c);
                try local_servers.append(scratch.allocator(), i);
            }
            r.resolved.engine = try arena.dupe(mcp.engine.Config, local_engine.items);
            r.resolved.engine_server = try arena.dupe(usize, local_servers.items);
        } else {
            try local_engine.appendSlice(scratch.allocator(), resolved.engine);
            r.resolved.engine_server = try arena.dupe(usize, resolved.engine_server);
        }
        try r.pin_tracker.prepare(gpa, io, options.mod_pins, options.mods_root, local_engine.items, r.resolved.engine_server, r.resolved.servers, null);
        errdefer r.pin_tracker.deinit(gpa);
        const proxies = net_proxy.proxies();
        try r.engine.init(io, gpa, .{ .context = r, .prepare_tls = &tls_roots.prepareAnyClient, .allow = allow, .log = log, .slot_destroyed = onSlotDestroyed, .proxy = .{ .http = proxies.http, .https = proxies.https, .request = net_proxy.open }, .spawner = process_door.spawner }, .{
            .client = .{ .info = .{ .name = "fx", .version = options.client_version }, .capabilities = declaredCapabilities(options.questions) },
            .gate = mcp.core.engine.limitsFor(options.idle_ms),
            .judge = dropped_tools.judge(&r.gpa),
        }, local_engine.items);
        errdefer r.engine.deinit();
        r.pin_tracker.commit(gpa, options.mod_pins);
        try r.publish();
        if (owner_thread) r.thread = try std.Thread.spawn(.{}, run, .{r});
    }

    /// Replaced: from now until `teardown` counts its servers as gone, no other runtime starts a server.
    /// This one still takes every request, so calls that began here finish.
    pub fn retire(r: *Runtime) void {
        if (!r.retired.swap(true, .acq_rel)) retireStarted();
    }

    /// Whether requests that could start a server wait: a retired runtime
    /// elsewhere still has servers.
    fn waitsForRetired(r: *const Runtime) bool {
        return !r.retired.load(.acquire) and retiring.load(.acquire) != 0;
    }

    /// `teardown`, then the end of the retired count, for a runtime that does not live inside something that is
    /// freed after it.
    pub fn deinit(r: *Runtime) void {
        if (r.teardown()) retiredHostFreed();
    }

    /// Ends every waiting request, stops the servers, joins the owner, and awaits the store cleanups it started.
    /// A retired runtime's servers count as gone before that wait, so a cleanup that waits on another fx's store lock
    /// never holds back another runtime's servers. Returns whether the runtime was retired: then the caller frees the
    /// memory it lives in and calls `retiredHostFreed`, so that nothing counts it as freed while that memory is still
    /// allocated.
    pub fn teardown(r: *Runtime) bool {
        r.mutex.lockUncancelable(r.io);
        r.stopping = true;
        r.mutex.unlock(r.io);
        r.engine.wake();
        // The no-thread path is for tests only: one started with `startOwner(…, false)` ends its owner's steps here.
        // It is compiled only into tests, so other builds, such as the terminal wasm, never reach the owner's loop.
        if (r.thread) |t| t.join() else if (builtin.is_test) r.shutdown();
        // The owner ended every request; let their callers leave first. A cancel does not end this short wait: it
        // ends the cleanup wait below, and then stays requested for the caller.
        var canceled = false;
        while (r.active.load(.acquire) != 0) {
            std.Io.sleep(r.io, .fromMilliseconds(1), .awake) catch |err| switch (err) {
                error.Canceled => {
                    canceled = true;
                    if (builtin.is_test) noteTeardownCancel();
                },
            };
        }
        if (canceled) r.io.recancel();
        // The owner stopped the servers and has ended: other runtimes may start theirs now, while the store cleanups
        // the owner started still run (`tests/tla/mcp_host/HostSwap.tla` `NoServerBesideRetired`).
        const was_retired = r.retired.load(.acquire);
        if (was_retired) retiredServersGone();
        // No more cleanups start: once they end, nothing of this runtime still runs. fx's own exit never tears a
        // runtime down (`signalServersForExit`), so this wait is not part of its exit budget.
        r.pin_tracker.awaitCleanups(r.io);
        r.queue.deinit(r.gpa);
        r.calls.deinit(r.gpa);
        r.tool_waiters.deinit(r.gpa);
        r.logins.deinit(r.gpa);
        for (r.logouts.items) |l| if (l.kept) |kept| kept.deinit(r.gpa);
        r.logouts.deinit(r.gpa);
        r.refreshes.deinit(r.gpa);
        for (r.url_questions.items) |q| r.gpa.free(q.id);
        r.url_questions.deinit(r.gpa);
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.deinit(r.gpa);
        r.held.deinit(r.gpa);
        r.finished.deinit(r.gpa);
        r.gpa.free(r.flags);
        r.gpa.free(r.ids);
        r.gpa.free(r.tools_epochs);
        r.snapshot_arena.deinit();
        r.arena.deinit();
        r.pin_tracker.deinit(r.gpa);
        r.* = undefined;
        return was_retired;
    }

    /// The profile folder of the shared owner this session joins, or null
    /// when every server runs here. Any thread may call it.
    pub fn shareHome(r: *const Runtime) ?[]const u8 {
        return r.share_home;
    }

    /// Every configured server's status, copied into `alloc`. Waits for the
    /// owner to restore saved credentials, so `signed_in` is settled.
    pub fn statuses(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        if (!r.credentials_restored.isSet()) input_loop_guard.noteBlockingWork(.mcp_credentials_restored);
        r.credentials_restored.waitUncancelable(r.io);
        return r.statusesNow(alloc);
    }

    /// `statuses` without the wait, for the UI thread's periodic refreshes,
    /// which must not hold up a frame: until the owner restored saved
    /// credentials, every server reads as not signed in.
    pub fn statusesNow(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const out = try alloc.alloc(Status, r.snapshot.len);
        for (r.snapshot, out) |s, *o| {
            o.* = s;
            o.name = try alloc.dupe(u8, s.name);
            if (s.mod_name) |m| o.mod_name = try alloc.dupe(u8, m);
            if (s.target) |t| o.target = try alloc.dupe(u8, t);
            if (s.version) |v| o.version = try alloc.dupe(u8, v);
            if (s.last_error) |e| o.last_error = try alloc.dupe(u8, e);
            if (s.tools_error) |t| o.tools_error = try alloc.dupe(u8, t);
            if (s.missing) |m| o.missing = try alloc.dupe(u8, m);
            if (s.instructions) |t| o.instructions = try alloc.dupe(u8, t);
            o.reason = try login_words.copy(alloc, s.reason);
        }
        return out;
    }

    /// What the model is told of why server `name` needs a login, in `alloc`
    /// (`login_words.modelText`): null when it isn't waiting for a login, or
    /// nothing is known of why.
    pub fn loginReason(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            if (!s.needs_login) return null;
            return login_words.modelText(alloc, s.name, s.reason);
        };
        return null;
    }

    /// Server `name`'s instructions, copied into `alloc`; null when it gave
    /// none or there is no such server.
    pub fn instructions(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            const text = s.instructions orelse return null;
            return try alloc.dupe(u8, text);
        };
        return null;
    }

    /// Server `name`'s count of the times its tools may have changed; 0 for
    /// none by that name. Read before asking for a list: a list asked for
    /// under an older count is out of date.
    pub fn toolsEpoch(r: *Runtime, name: []const u8) u64 {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const i = r.serverIndex(name) orelse return 0;
        return r.tools_epochs[i].load(.acquire);
    }

    /// The resolved servers, in config order. A reload replaces the list,
    /// but the one returned, and its names, stay valid until `deinit`.
    pub fn servers(r: *Runtime) []const config.Server {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.resolved.servers;
    }

    /// The server's tools, starting it if needed; blocks until it has them,
    /// can't get them, or `cancel` is set. Results are owned by `alloc`.
    pub fn tools(r: *Runtime, alloc: Allocator, server: []const u8, cancel: ?*const std.atomic.Value(bool)) Error!ToolsResult {
        var req: Request = .{ .kind = .{ .tools = server }, .alloc = alloc };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .tools => |t| t,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Reads, on the owner thread and without waiting, whether each stdio
    /// server's command names a program fx can find, so the status line
    /// names one that would fail before anything starts it
    /// (`Status.command_missing`). It reads only the file system and starts
    /// no process; a reload reads the new config the same way once this
    /// ran. The terminal asks for it after its first frame, so the check
    /// never delays the first screen or the input.
    pub fn checkCommands(r: *Runtime) Error!void {
        const req = try r.gpa.create(Request);
        req.* = .{ .kind = .check_commands, .alloc = r.gpa, .owned = true };
        r.post(req) catch |err| {
            r.gpa.destroy(req);
            return err;
        };
    }

    /// The names in server `name`'s tool list that fx already holds, owned by
    /// `alloc`. It never starts the server or asks it for its list, so the
    /// toolbox menu can name a ready server's tools without waiting on it.
    pub fn knownTools(r: *Runtime, alloc: Allocator, name: []const u8) Error!KnownTools {
        var req: Request = .{ .kind = .{ .known_tools = name }, .alloc = alloc };
        try r.submit(&req, null);
        return switch (req.result) {
            .known => |known| known,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Starts getting server `name`'s tool list without waiting, so several
    /// servers start at once; `tools` then waits less. `name` is one of
    /// `servers()`' names, which outlive the runtime.
    pub fn prepare(r: *Runtime, name: []const u8) Error!void {
        const req = try r.gpa.create(Request);
        req.* = .{ .kind = .{ .need = name }, .alloc = r.gpa, .owned = true };
        r.post(req) catch |err| {
            r.gpa.destroy(req);
            return err;
        };
    }

    /// Starts getting the tool list of every server whose tool names fx holds
    /// none of, in memory or kept from a last list (`saved_tool_names.zig`),
    /// without waiting, so the model gets their names for the next prompt. The
    /// first prompt asks for it; every other server waits until something
    /// needs it, so a launch runs no MCP process
    /// (`tests/tla/mcp_host/HostLifecycle.tla` `QuietLaunch`,
    /// `UnlistedStartedAfterPrompt`).
    pub fn prepareUnlisted(r: *Runtime) Error!void {
        const req = try r.gpa.create(Request);
        req.* = .{ .kind = .need_unlisted, .alloc = r.gpa, .owned = true };
        r.post(req) catch |err| {
            r.gpa.destroy(req);
            return err;
        };
    }

    /// Takes the changed config in place: a server whose config is the same
    /// keeps running, with its connection, calls, sign-in, and tools. The
    /// rest go: a removed one stops, its calls ending cancelled, and one
    /// added or changed starts fresh, once that name's old process is gone.
    /// `configs` and `inherited` are read only during the call. The host's
    /// lifecycle is modeled in `tests/tla/mcp_host/HostLifecycle.tla`.
    pub fn reload(r: *Runtime, configs: []const mcp_contract.McpServerConfig, inherited: *const std.process.Environ.Map) Error!Reloaded {
        return r.reloadWithPins(configs, inherited, if (!mods_included) .{} else null, if (!mods_included) .{} else null);
    }

    pub fn reloadWithPins(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) Error!Reloaded {
        var req: Request = .{ .kind = .{ .reload = .{ .configs = configs, .inherited = inherited, .mod_pins = mod_pins, .mods_root = mods_root } }, .alloc = r.gpa };
        try r.submit(&req, null);
        return switch (req.result) {
            .reloaded => |done| done,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Calls `tool` with a JSON object (or null), after fx's permission
    /// allowed it; blocks until it ends. Setting `cancel` cancels it. The
    /// server's questions go to `asker`, and are declined without one.
    pub fn call(
        r: *Runtime,
        alloc: Allocator,
        server: []const u8,
        tool: []const u8,
        arguments: ?[]const u8,
        cancel: ?*const std.atomic.Value(bool),
        asker: ?Asker,
    ) Error!CallResult {
        return r.callObserved(alloc, server, tool, arguments, cancel, asker, null, null);
    }

    pub fn callObserved(r: *Runtime, alloc: Allocator, server: []const u8, tool: []const u8, arguments: ?[]const u8, cancel: ?*const std.atomic.Value(bool), asker: ?Asker, progress: ?mcp_contract.ProgressSink, observed: ?observation.McpCall) Error!CallResult {
        var req: Request = .{ .kind = .{ .call = .{ .server = server, .tool = tool, .arguments = arguments } }, .alloc = alloc, .asker = asker, .progress = progress, .observation = observed };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .call => |c| c,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Starts signing in to an HTTP server: a `.authorize` notice carries the
    /// URL, and `.signed_in` or `.sign_in_failed` ends it. Once `cancel` is
    /// set, a login still queued ends with `error.Cancelled` without starting;
    /// one the owner already runs ends with its step.
    pub fn login(r: *Runtime, server: []const u8, open_browser: bool, cancel: ?*const std.atomic.Value(bool)) Error!void {
        var req: Request = .{ .kind = .{ .login = .{ .server = server, .open_browser = open_browser } }, .alloc = r.gpa };
        try r.submit(&req, cancel);
        switch (req.result) {
            .ok => {},
            .failed => |err| return err,
            else => unreachable,
        }
    }

    /// Finishes a login with the address the browser came back to, when it
    /// was pasted instead of reaching the listener.
    pub fn finishLogin(r: *Runtime, server: []const u8, url: []const u8) Error!void {
        var req: Request = .{ .kind = .{ .finish_login = .{ .server = server, .url = url } }, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    /// Signs out: the token is revoked where the server can, and forgotten.
    /// `failed_lease` says what a revocation the server refuses does with
    /// its kept sign-out's lease. Once `cancel` is set, the logout stops
    /// waiting for its revocation: the sign-out stays done here, and its
    /// revocation stays kept to send again. The owner runs requests in order
    /// and never holds a logout, so a logout starts before a cancel reaches
    /// it; the owner's cancel step still ends one that is queued with
    /// `error.Cancelled` and changes nothing, which a test below pins.
    pub fn logout(r: *Runtime, server: []const u8, failed_lease: kept_sign_outs.FailedLease, cancel: ?*const std.atomic.Value(bool)) Error!Logout {
        var req: Request = .{ .kind = .{ .logout = server }, .alloc = r.gpa, .logout_failed_lease = failed_lease };
        try r.submit(&req, cancel);
        switch (req.result) {
            .ok => {},
            .failed => |err| return err,
            else => unreachable,
        }
        return .{ .kept = req.logout_kept, .revocation = req.logout_revocation, .retry_later = req.logout_retry_later };
    }

    /// Every server that needs a login takes one saved since by another fx,
    /// if there is one, before a status is shown.
    pub fn pickUpLogins(r: *Runtime) Error!void {
        var req: Request = .{ .kind = .pick_up, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    fn submitOk(r: *Runtime, req: *Request) Error!void {
        try r.submit(req, null);
        switch (req.result) {
            .ok => {},
            .failed => |err| return err,
            else => unreachable,
        }
    }

    /// Queues `req` and waits for the owner to finish it. A cancel is sent
    /// once when `cancel` is set, and waited for too, so the owner never
    /// holds a request that has gone. When the terminal hangs up at a
    /// question, the question gets its null answer and the cancel goes out
    /// once, in that order: the owner handles the answer before the cancel.
    /// After a hang-up nothing asks the terminal again, so the call ends
    /// without waiting on the server or on the dead terminal.
    fn submit(r: *Runtime, req: *Request, cancel: ?*const std.atomic.Value(bool)) Error!void {
        // A call, a tools wait, or a login cancelled before it is queued is
        // never queued: the owner would send the call, start the server for
        // its list, or open the login's listener and browser, before it reads
        // the cancel. Each ends as one that a cancel takes from the queue
        // does. A logout keeps its cancel's own meaning: it still signs out
        // and stops waiting for its revocation. A tools wait cancelled once
        // queued still starts the list; only its wait ends.
        if (cancel) |flag| if (flag.load(.acquire)) switch (req.kind) {
            .call => {
                req.result = .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } };
                return;
            },
            .tools, .login => {
                req.result = .{ .failed = error.Cancelled };
                return;
            },
            else => {},
        };
        input_loop_guard.noteBlockingWork(.mcp_owner_request);
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        const io = r.io;
        try r.post(req);
        var cancel_req: Request = .{ .kind = .{ .cancel = req }, .alloc = r.gpa };
        var cancel_tried = false;
        var cancel_sent = false;
        var hung_up = false;
        // Only the owner ends the request, so a cancel of the caller's task does not end this wait; it stays
        // requested for the caller once the request ended. A timeout only goes back to the check.
        var canceled = false;
        while (!req.done.isSet()) {
            req.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                error.Canceled => {
                    canceled = true;
                    if (builtin.is_test) noteSubmitCancel();
                },
                error.Timeout => {},
            };
            if (req.asker) |asker| {
                r.askWaiting(req, if (hung_up) null else asker) catch {
                    hung_up = true;
                };
            }
            if (req.progress) |sink| r.reportProgress(req, sink);
            const cancelled = if (cancel) |flag| flag.load(.acquire) else false;
            if (!cancel_tried and (hung_up or cancelled)) {
                cancel_tried = true;
                // When stopping, the owner ends the request itself.
                cancel_sent = if (r.post(&cancel_req)) |_| true else |err| blk: {
                    if (err != error.Stopped) debug_trace.logf("mcp", "MCP cancel not sent server={s} reason={s}", .{ req.kind.starts() orelse "none", dropReason(err) });
                    break :blk false;
                };
            }
        }
        if (canceled) io.recancel();
        if (cancel_sent) cancel_req.done.waitUncancelable(io);
        // A note that came with the end is shown too, and freed.
        if (req.progress) |sink| r.reportProgress(req, sink);
        if (hung_up) return error.TerminalHungUp;
    }

    /// On the caller's thread: passes the latest note the owner left, if
    /// any, to the call's progress sink.
    fn reportProgress(r: *Runtime, req: *Request, sink: mcp_contract.ProgressSink) void {
        r.mutex.lockUncancelable(r.io);
        const note = req.note orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.note = null;
        r.mutex.unlock(r.io);
        defer if (note.message) |m| r.gpa.free(m);
        sink.callback(sink.context, note);
    }

    /// On the caller's thread: asks the question the owner left, if any, and
    /// posts the answer back. The call may end meanwhile; the answer is then
    /// dropped.
    /// A null `asker` means the terminal already hung up: the question gets the
    /// null answer at once, and nobody is asked. A hang-up still gets the null
    /// answer the server expects, and then the caller learns of it, so the
    /// question ends the call instead of declining it. The owner handles that
    /// answer before the cancel that `submit` posts after it.
    fn askWaiting(r: *Runtime, req: *Request, asker: ?Asker) error{TerminalHungUp}!void {
        r.mutex.lockUncancelable(r.io);
        var pending = req.question orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.question = null;
        r.mutex.unlock(r.io);
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        var hung_up = asker == null;
        var answer: ?[]u8 = null;
        if (asker) |a| {
            answer = a.ask(a.context, scratch.allocator(), .{
                .server = pending.name,
                .input_requests_json = pending.json,
                .requests = switch (pending.reply) {
                    .input => |input| input.requests,
                    else => &.{},
                },
                .version = pending.version,
                .url_wait = if (pending.reply == .url_wait) &req.url_signal else null,
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP question not answered server={s} err={s}", .{ pending.name, @errorName(err) });
                if (err == error.TerminalHungUp) hung_up = true;
                break :blk null;
            };
        }
        const reply = r.gpa.create(Request) catch {
            // The server gets no answer. A hang-up still cancels the call, from `submit`.
            debug_trace.logf("mcp", "MCP answer dropped server={s} reason=out of memory", .{pending.name});
            pending.deinit(r.gpa);
            if (hung_up) return error.TerminalHungUp;
            return;
        };
        reply.* = .{ .kind = .{ .answer = .{ .pending = pending, .json = null, .hung_up = hung_up } }, .alloc = r.gpa, .owned = true };
        if (answer) |text| reply.kind.answer.json = r.gpa.dupe(u8, text) catch blk: {
            debug_trace.logf("mcp", "MCP answer text dropped server={s} reason=out of memory", .{pending.name});
            break :blk null;
        };
        r.post(reply) catch |err| {
            debug_trace.logf("mcp", "MCP answer not queued server={s} reason={s}", .{ pending.name, dropReason(err) });
            r.finish(reply, .ok);
        };
        if (hung_up) return error.TerminalHungUp;
    }

    fn post(r: *Runtime, req: *Request) Error!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.stopping) return error.Stopped;
        try r.queue.append(r.gpa, req);
        r.engine.wake();
    }

    // ---- the owner thread ----

    fn run(r: *Runtime) void {
        r.restoreCredentials();
        while (true) {
            const stopping = r.drain();
            r.flush();
            if (stopping) break;
            const event = r.engine.next(r.waitMs()) catch |err| {
                debug_trace.logf("mcp", "MCP engine step failed err={s}", .{@errorName(err)});
                std.Io.sleep(r.io, .fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (event) |e| r.onEvent(e) catch |err| {
                debug_trace.logf("mcp", "MCP event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
            };
            // The shared servers' events come from the owner, in the shape
            // the engine's do, so `onEvent` handles both.
            if (r.shared) |*s| {
                while (s.take()) |e| {
                    r.onEvent(e) catch |err| debug_trace.logf("mcp", "MCP shared event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
                }
                // A key the owner refused runs in this session from now on,
                // while every other shared key keeps its owner.
                while (s.nextRefused()) |refused| {
                    defer r.gpa.free(refused);
                    r.runHere(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP server not run in this session server={s} reason=owner refused it err={s}", .{ refused, @errorName(err) });
                        continue;
                    };
                    r.engine.needTools(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ refused, @errorName(err) });
                    };
                }
            }
            // A shared owner that exited is reaped here, at least once a
            // second, so none stays a zombie while fx runs.
            process_group.reapOutliving();
            r.expireLogins();
            r.endLogouts();
            r.retryRefreshes();
            r.flush();
        }
        r.shutdown();
    }

    /// Publishes the snapshot, keeps the tool names of new lists, then wakes the requests finished before it.
    fn flush(r: *Runtime) void {
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
        // Before the wake: a program that exits once it has a list, as `fx mcp show` does, would end the write.
        r.keepToolNames();
        for (r.finished.items) |req| req.done.set(r.io);
        r.finished.clearRetainingCapacity();
    }

    /// Keeps the names of each ready server's tools on disk when its list changed since fx last kept them, so the
    /// next launch's toolbox menu names them before the server runs (`saved_tool_names.zig`). Owner thread only, and
    /// after `publish`, so no reader of the statuses waits on the write. A write that fails is not tried again until
    /// the list changes, and a list held when its login ended is not written at all.
    fn keepToolNames(r: *Runtime) void {
        if (comptime host_target.is_wasm) return;
        const dir = r.options.tool_names_dir orelse return;
        for (r.resolved.servers, r.flags, 0..) |s, *flags, i| {
            const key = s.list_key orelse continue;
            if (s.held != null) continue;
            const st = r.statusOf(i) orelse continue;
            if (st.phase != .ready or !st.tools_known or st.tools_pending) continue;
            const list = r.toolListOf(s.name) catch continue;
            const fingerprint = list.fingerprint();
            if (flags.names_settled == fingerprint) continue;
            flags.names_settled = fingerprint;
            r.writeToolNames(dir, key, list) catch |err| {
                debug_trace.logf("mcp", "MCP tool names not kept server={s} err={s}", .{ s.name, @errorName(err) });
            };
        }
    }

    /// Notes, for each stdio server that runs from config, whether its
    /// command names a program fx can find, as the spawn would look for it:
    /// in fx's own `PATH`, from the folder the server starts in. Owner
    /// thread only.
    fn checkCommandsNow(r: *Runtime) void {
        if (comptime host_target.is_wasm) return;
        const path_env = io_mod.getenv("PATH") orelse command_check.default_path;
        for (r.resolved.servers, r.flags, 0..) |s, *flag, i| {
            if (s.held != null or s.transport != .stdio) continue;
            const launch = r.stdioLaunchOf(i) orelse continue;
            if (launch.argv.len == 0) continue;
            flag.command_missing = !command_check.found(r.io, launch.argv[0], path_env, launch.cwd);
        }
    }

    /// What server `i` runs, from the config it runs from: this session's
    /// engine, or the shared owner it registered with. Owner thread only.
    fn stdioLaunchOf(r: *Runtime, i: usize) ?StdioLaunch {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*sh| if (sh.configOf(name)) |c| return switch (c.transport) {
            .stdio => |p| .{ .argv = p.argv, .cwd = p.cwd },
            else => null,
        };
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return switch (r.engine.configOf(k).transport) {
            .stdio => |p| .{ .argv = p.argv, .cwd = p.cwd },
            else => null,
        };
    }

    const StdioLaunch = struct { argv: []const []const u8, cwd: ?[]const u8 };

    /// Whether fx holds names of server `i`'s tools: a list it accepted, or
    /// names it kept from a last list that it can read. Owner thread only.
    fn namesHeld(r: *Runtime, i: usize) bool {
        if (r.statusOf(i)) |st| if (st.tools_known) return true;
        if (comptime host_target.is_wasm) return false;
        const dir = r.options.tool_names_dir orelse return false;
        const key = r.resolved.servers[i].list_key orelse return false;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const names = saved_tool_names.read(scratch.allocator(), dir, key) catch |err| {
            debug_trace.logf("mcp", "MCP saved tool names not read server={s} err={s}", .{ r.resolved.servers[i].name, @errorName(err) });
            return false;
        };
        return names != null;
    }

    /// Server `i`'s login ended: removes the names fx kept of its tools, so the next login, maybe of another
    /// account, shows none of them before its own list comes. The list
    /// the engine still holds came for the login that ended, so only another list is kept again.
    fn forgetToolNames(r: *Runtime, i: usize) void {
        r.flags[i].names_settled = r.heldListFingerprint(i);
        if (comptime host_target.is_wasm) return;
        const dir = r.options.tool_names_dir orelse return;
        const key = r.resolved.servers[i].list_key orelse return;
        saved_tool_names.remove(dir, key) catch |err| {
            debug_trace.logf("mcp", "MCP saved tool names not removed server={s} err={s}", .{ r.resolved.servers[i].name, @errorName(err) });
        };
    }

    /// The `fingerprint` of the list server `i` holds, or null when it holds none.
    fn heldListFingerprint(r: *Runtime, i: usize) ?u64 {
        const st = r.statusOf(i) orelse return null;
        if (!st.tools_known) return null;
        const list = r.toolListOf(r.resolved.servers[i].name) catch return null;
        return list.fingerprint();
    }

    /// Writes the names of the tools of `list` that the host's reading keeps, as `copyTools` lists them.
    fn writeToolNames(r: *Runtime, dir: []const u8, key: saved_tool_names.Key, list: *const mcp.tools.List) !void {
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var reading: std.heap.ArenaAllocator = .init(r.gpa);
        defer reading.deinit();
        for (0..list.len()) |k| {
            const tool = list.get(k);
            _ = reading.reset(.retain_capacity);
            switch (try dropped_tools.read(reading.allocator(), tool.raw)) {
                .tool => try names.append(a, tool.name),
                .left_out => {},
            }
        }
        try saved_tool_names.write(r.gpa, dir, key, names.items);
    }

    /// Takes the queued requests and handles them; true once stopping.
    fn drain(r: *Runtime) bool {
        r.holding = false;
        while (true) {
            r.mutex.lockUncancelable(r.io);
            const stopping = r.stopping;
            var taken = r.queue;
            r.queue = .empty;
            var after_reload = false;
            if (!stopping) {
                // A reload ends its batch: what came after it waits for the
                // next one, so it is held against the servers it dropped.
                var batch = taken.items.len;
                for (taken.items, 0..) |req, k| if (req.kind == .reload) {
                    batch = k + 1;
                    break;
                };
                const retiring_now = r.waitsForRetired();
                var kept: usize = 0;
                for (taken.items[0..batch]) |req| {
                    // What could start a server waits, in order, while a
                    // retired runtime's servers stop, or while the process a
                    // reload dropped under that server's name does, so a
                    // server never runs twice.
                    const dropped_stopping = if (req.kind.starts()) |name| r.engine.stopping(name) else false;
                    if ((retiring_now and req.kind.mayStart()) or dropped_stopping) held: {
                        r.queue.append(r.gpa, req) catch break :held; // out of memory: handled now
                        // The count of retired runtimes can fall to 0 before the owner naps, and nothing wakes it then
                        // (`tests/tla/mcp_host/OwnerWake.tla` `HeldStartLooksAgainSoon`).
                        r.holding = true;
                        continue;
                    }
                    taken.items[kept] = req;
                    kept += 1;
                }
                const rest = taken.items[batch..];
                if (rest.len > 0) {
                    if (r.queue.appendSlice(r.gpa, rest)) |_| {
                        after_reload = true;
                    } else |_| {
                        // Out of memory: handled now, after the reload.
                        @memmove(taken.items[kept..][0..rest.len], rest);
                        kept += rest.len;
                    }
                }
                taken.shrinkRetainingCapacity(kept);
            }
            r.mutex.unlock(r.io);
            defer taken.deinit(r.gpa);
            for (taken.items) |req| {
                if (stopping) {
                    if (req.owned) switch (req.kind) {
                        .answer => |a| debug_trace.logf("mcp", "MCP request dropped kind=answer server={s} reason=stopped", .{a.pending.name}),
                        .finish_login => |f| debug_trace.logf("mcp", "MCP request dropped kind=finish_login server={s} reason=stopped", .{f.server}),
                        else => {},
                    };
                    r.finish(req, .{ .failed = error.Stopped });
                    continue;
                }
                r.handle(req) catch |err| {
                    debug_trace.logf("mcp", "MCP request failed kind={s} err={s}", .{ @tagName(req.kind), @errorName(err) });
                    r.finish(req, .{ .failed = switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.TooManyCalls => error.ServerFull,
                        else => error.Failed,
                    } });
                };
            }
            if (stopping or !after_reload) return stopping;
        }
    }

    /// Takes `req` out of the queue; false when it isn't there.
    fn unqueue(r: *Runtime, req: *Request) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.queue.items, 0..) |queued, k| if (queued == req) {
            _ = r.queue.orderedRemove(k);
            return true;
        };
        return false;
    }

    fn handle(r: *Runtime, req: *Request) !void {
        switch (req.kind) {
            .tools => |name| {
                const i = r.serverIndex(name) orelse return r.finish(req, .{ .tools = .unknown_server });
                if (r.heldReason(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = try why } });
                if (r.loginFor(i) == null and try r.needsLoginAfterPickUp(i)) {
                    if (try r.unreadText(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = why } });
                    return r.finish(req, .{ .tools = .needs_login });
                }
                // Between tries too, it waits for the next start, and a
                // failed start ends it with the reason, as a call waits.
                try r.tool_waiters.ensureUnusedCapacity(r.gpa, 1);
                try r.needToolsOf(r.resolved.servers[i].name);
                r.tool_waiters.appendAssumeCapacity(.{ .server = i, .request = req });
            },
            .pick_up => {
                for (r.flags, 0..) |f, i| if (f.needs_login) {
                    _ = try r.pickUpLogin(i);
                };
                r.finish(req, .ok);
            },
            .known_tools => |name| {
                const i = r.serverIndex(name) orelse return r.finish(req, .{ .known = .none });
                if (r.resolved.servers[i].held != null) return r.finish(req, .{ .known = .none });
                // A sign-out or a lost login keeps the list it read, as the
                // status keeps its count but says `needs login` instead.
                if (r.flags[i].needs_login) return r.finish(req, .{ .known = .needs_login });
                const status = r.statusOf(i) orelse return r.finish(req, .{ .known = .none });
                if (!status.tools_known) return r.finish(req, .{ .known = .none });
                r.finish(req, .{ .known = .{ .names = try r.copyToolNames(req.alloc, name) } });
            },
            .need => |name| {
                if (r.engineServer(name)) |i| {
                    // Speculative prefetch with no waiter: leave servers needing login or with a sign-in
                    // in flight idle so `.tools` and `.call` perform the single credential pickup without
                    // sending unauthenticated probes (`tests/tla/mcp_host/HostLifecycle.tla` Need).
                    if (r.loginFor(i) != null or r.flags[i].needs_login) return r.finish(req, .ok);
                    r.needToolsOf(name) catch |err| {
                        debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ name, @errorName(err) });
                    };
                }
                r.finish(req, .ok);
            },
            .need_unlisted => {
                // Each start goes through the queue as its own `.need`, so it waits, as one does, while the process a
                // reload dropped under the server's name still stops, and a server never runs twice
                // (`tests/tla/mcp_host/HostLifecycle.tla` `OneProcessPerServer`).
                for (r.resolved.servers, 0..) |s, i| {
                    if (s.held != null or r.namesHeld(i)) continue;
                    r.prepare(s.name) catch |err| {
                        debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ s.name, @errorName(err) });
                    };
                }
                r.finish(req, .ok);
            },
            .check_commands => {
                r.commands_checked = true;
                r.checkCommandsNow();
                r.finish(req, .ok);
            },
            .reload => |c| {
                const reloaded = try r.applyReload(c.configs, c.inherited, c.mod_pins, c.mods_root);
                if (r.commands_checked) r.checkCommandsNow();
                r.finish(req, .{ .reloaded = reloaded });
            },
            .call => |c| {
                const i = r.serverIndex(c.server) orelse return r.finish(req, .{ .call = .unknown_server });
                if (r.resolved.servers[i].held != null) return r.finish(req, .{ .failed = error.Held });
                if (r.flags[i].needs_login) _ = try r.pickUpLogin(i);
                try r.send(req, i);
            },
            .cancel => |target| {
                // One still waiting in the queue, held while a retired host's
                // servers stop, ends here without reaching its server.
                if (r.unqueue(target)) {
                    r.finish(target, switch (target.kind) {
                        .call => .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } },
                        else => .{ .failed = error.Cancelled },
                    });
                    return r.finish(req, .ok);
                }
                var it = r.calls.iterator();
                while (it.next()) |entry| if (entry.value_ptr.* == target) {
                    try r.cancelCall(entry.key_ptr.*);
                    break;
                };
                // A call held for its URLs ends here.
                if (r.isHeld(target)) r.endHeld(target, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } });
                // A tools waiter just stops waiting; the list still arrives.
                for (r.tool_waiters.items, 0..) |w, k| if (w.request == target) {
                    _ = r.tool_waiters.swapRemove(k);
                    r.finish(target, .{ .failed = error.Cancelled });
                    break;
                };
                // A logout is done locally; only the wait for the revocation
                // stops, and its sign-out stays kept.
                for (r.logouts.items, 0..) |l, k| if (l.request == target) {
                    _ = r.logouts.swapRemove(k);
                    r.endLogout(l, .unanswered);
                    break;
                };
                r.finish(req, .ok);
            },
            .login => |l| try r.startLogin(req, l.server, l.open_browser),
            .finish_login => |f| {
                const i = r.engineServer(f.server) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=unknown server", .{f.server});
                    return r.finish(req, .{ .failed = error.UnknownServer });
                };
                const l = r.loginFor(i) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=not signing in", .{f.server});
                    return r.finish(req, .{ .failed = error.NotSigningIn });
                };
                const url = req.owned_url orelse try r.gpa.dupe(u8, f.url);
                req.owned_url = null;
                if (l.callback) |old| r.gpa.free(old);
                l.callback = url;
                try r.engine.finishSignIn(r.resolved.servers[i].name, url);
                r.finish(req, .ok);
            },
            .answer => |a| {
                // `finish` frees the pending question and the answer.
                defer r.finish(req, .ok);
                const name = a.pending.name;
                var scratch: std.heap.ArenaAllocator = .init(r.gpa);
                defer scratch.deinit();
                switch (a.pending.reply) {
                    .input => |input| {
                        const values = if (a.json) |json| inputValuesOf(scratch.allocator(), json, input.requests) else null;
                        if (values) |v| r.respondCall(input.call, v) catch |err| {
                            debug_trace.logf("mcp", "MCP answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        } else {
                            if (r.calls.get(input.call)) |asking| asking.declined = true;
                            // The input request was declined, and this call
                            // should end now; say when the engine didn't take
                            // the cancel, since the call then waits its deadline.
                            r.cancelCall(input.call) catch |err| {
                                debug_trace.logf("mcp", "MCP declined input cancel not sent server={s} err={s}", .{ name, @errorName(err) });
                            };
                        }
                    },
                    .elicit => |id| {
                        // Elicitation ids are per run of a server: the one a
                        // reload replaced never hears it, and nor does its
                        // successor.
                        if (r.serverById(a.pending.server) == null) {
                            debug_trace.logf("mcp", "MCP elicitation answer dropped server={s} reason=the server was reloaded", .{name});
                            return;
                        }
                        const answer = elicitAnswer(scratch.allocator(), a.json) orelse mcp.elicitation.Answer{ .action = .decline };
                        r.answerOn(name, id, answer) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                    },
                    // The call may have ended meanwhile; it is used only while held.
                    .url_consent => |held| if (r.isHeld(held) and held.url_phase == .consent) {
                        const choice = urlChoice(scratch.allocator(), a.json, held.urls.items.len);
                        const action: @FieldType(mcp.elicitation.Answer, "action") = switch (choice) {
                            .accepted => .accept,
                            .declined => .decline,
                            .cancelled => .cancel,
                        };
                        // Nothing goes back to the server: accept is consent, and
                        // the engine waits for each completion.
                        for (held.urls.items) |need| if (!need.dropped) r.answerOn(name, need.id, .{ .action = action }) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                        held.url_phase = .none;
                        if (choice != .accepted) return r.endHeld(held, null);
                        held.url_signal.status.store(.pending, .release);
                        held.url_signal.wake.store(false, .release);
                        r.askUrls(held, .waiting) catch |err| {
                            logUrlCallEnded(name, "wait", err);
                            r.endHeld(held, null);
                        };
                    },
                    // Every completion came, or the user chose Retry. The
                    // signal wins over a choice made as it came, as on screen.
                    .url_wait => |held| if (r.isHeld(held) and held.url_phase == .waiting) {
                        // The terminal hung up: the call ends even when its URLs completed.
                        if (a.hung_up) return r.endHeld(held, null);
                        const completed = held.url_signal.status.load(.acquire) == .completed;
                        if (!completed and urlChoice(scratch.allocator(), a.json, held.urls.items.len) != .accepted) return r.endHeld(held, null);
                        r.callAgain(held);
                    },
                }
            },
            .logout => |name| {
                const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = error.UnknownServer });
                const s = r.resolved.servers[i];
                if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
                // The saved login is the one every other fx uses, and another fx
                // may have saved it after this one took its own: it's revoked
                // too, or it would stay valid at the server
                // (`tests/tla/mcp_host/SharedLogins.tla` LogoutRevokesSaved).
                const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
                    else => blk: {
                        debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                        break :blk null;
                    },
                };
                defer if (saved) |c| secret.zeroAndFree(r.gpa, c);
                // Each revocation is kept before the saved login goes, so one
                // the server never confirms is sent again later
                // (`kept_sign_outs.zig`).
                var held_token = try r.keepHeldSignOut(i);
                defer if (held_token) |kept| kept.deinit(r.gpa);
                const revokes_saved = if (saved) |c| !r.holds(i, c) else false;
                var saved_token = if (revokes_saved) r.keepSignOut(saved.?, s.url.?) else null;
                defer if (saved_token) |kept| kept.deinit(r.gpa);
                // The saved login goes first: a store that can't be read leaves
                // the session signed in rather than half signed out.
                if (r.ensureCredentialStore().remove(r.gpa, s.credentialKey())) |_| {} else |err| switch (err) {
                    error.CredentialStoreUnreadable => {
                        // Nothing is revoked, so nothing stays kept.
                        if (held_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        if (saved_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        return r.finish(req, .{ .failed = error.CredentialStoreUnreadable });
                    },
                    else => {
                        debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
                        req.logout_kept = err;
                    },
                }
                // After the store's checks, as the login: a logout that can't read it keeps both.
                r.forgetToolNames(i);
                try r.engine.signOut(s.name);
                // The engine waits for its latest revocation only.
                var last = &held_token;
                if (saved) |c| if (revokes_saved and try r.engine.adoptCredential(s.name, c)) {
                    debug_trace.logf("mcp", "MCP logout also revokes server={s} reason=another fx saved a newer login", .{s.name});
                    try r.engine.signOut(s.name);
                    last = &saved_token;
                };
                // A new login that waits for its check request goes with the logout: its tokens
                // are gone, so the answer would have nothing to save, and "Signed in" would follow
                // a logout (`tests/tla/mcp_host/SignIn.tla` Logout, LoggedOutNeverSaved).
                if (r.confirmingLogin(i)) {
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=signed out while it waited for the server", .{s.name});
                    r.endLogin(i);
                    r.signInEnded(.{ .sign_in_failed = .{ .server = s.name, .reason = "signed out before the server answered" } }, .{ .host = .signed_out });
                }
                r.setLoginFlags(i, .{});
                // A program that exits next would lose a revocation still on
                // its way, so the logout ends when it's answered. Until then,
                // whether it worked isn't known.
                if (!r.engine.revoking(s.name)) {
                    // A kept revocation that isn't on its way couldn't be sent.
                    if (last.*) |kept| {
                        req.logout_revocation = .unconfirmed;
                        req.logout_retry_later = true;
                        kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, .refused, req.logout_failed_lease);
                    }
                    return r.finish(req, .ok);
                }
                req.logout_revocation = .unconfirmed;
                try r.logouts.append(r.gpa, .{ .server = i, .request = req, .deadline_ms = r.nowMs() + revoke_wait_ms, .kept = last.* });
                last.* = null;
            },
        }
    }

    fn startLogin(r: *Runtime, req: *Request, name: []const u8, open_browser: bool) !void {
        const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = if (r.serverIndex(name) == null) error.UnknownServer else error.Held });
        const s = r.resolved.servers[i];
        // Only HTTP servers sign in, and a shared server is stdio: the
        // transport decides first, so this is an answer, never an assert.
        if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
        // The sign-in already under way is the one asked for. Ending it would
        // close the port its browser comes back to while the engine keeps its
        // flow, so no sign-in could finish
        // (`tests/tla/mcp_host/SignIn.tla` FlowHasListener).
        if (r.loginFor(i)) |l| {
            // Its browser is done: the server is being asked about the new login.
            if (l.confirming) return r.finish(req, .ok);
            l.open_browser = l.open_browser or open_browser;
            if (l.url) |url| {
                r.notify(.{ .authorize = .{ .server = s.name, .url = url } });
                if (open_browser) r.openBrowser(s.name, url);
            }
            return r.finish(req, .ok);
        }
        // A sign-in that couldn't be saved would last only this session.
        r.ensureCredentialStore().check(r.gpa) catch |err| switch (err) {
            error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
            else => debug_trace.logf("mcp", "MCP credential store not checked server={s} err={s}", .{ s.name, @errorName(err) }),
        };
        var listener = loopback.Listener.open(r.io, s.callback_port) catch |err| switch (err) {
            // Only a fixed port can be another app's, and the message names it.
            error.AddressInUse => if (s.callback_port != null) return r.finish(req, .{ .failed = error.CallbackPortInUse }) else return err,
            else => return err,
        };
        const l = r.gpa.create(Login) catch |err| {
            listener.close(r.io);
            return err;
        };
        l.* = .{
            .runtime = r,
            .server = i,
            .name = s.name,
            .listener = listener,
            .deadline_ms = r.nowMs() + login_timeout_ms,
            .open_browser = open_browser,
        };
        l.listener.localhost = s.slack_app;
        r.logins.append(r.gpa, l) catch |err| {
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        l.group.concurrent(r.io, awaitBrowser, .{l}) catch |err| {
            _ = r.logins.pop();
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        var buffer: [64]u8 = undefined;
        r.engine.signIn(s.name, l.listener.redirectUri(&buffer)) catch |err| {
            r.endLogin(i);
            return err;
        };
        r.finish(req, .ok);
    }

    fn confirmingLogin(r: *const Runtime, server: usize) bool {
        const l = r.loginFor(server) orelse return false;
        return l.confirming;
    }

    /// The reason an `auth_required` event, or `engine.lostLogin`, gives, seen at `at_ms`.
    fn reasonOf(required: anytype, at_ms: i64) login_words.Reason {
        if (required.step_up) return .{ .kind = .more_scopes, .at_ms = at_ms };
        if (required.refused) |refused| return .{ .kind = .refresh_refused, .code = refused.code, .status = refused.status, .at_ms = at_ms };
        if (required.rejected) |rejected| return .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description, .status = rejected.status, .at_ms = at_ms };
        return .{};
    }

    /// An error the server named, for a log line: only a plain token, never its prose.
    fn logCode(code: ?[]const u8) []const u8 {
        const text = code orelse return "unnamed";
        return if (login_words.isLogSafeCode(text)) text else "unnamed";
    }

    /// The server answered the request that checks server `i`'s new login, or
    /// couldn't (`SignInEnd`). An accepted login, and one that couldn't be
    /// checked, is saved, then reported. A refused one is forgotten with
    /// nothing saved, and the sign-in fails with the server's words, so no
    /// other fx can take it (`tests/tla/mcp_host/SignIn.tla`
    /// `SignedInOnlyAfterCheck`, `RefusedNeverSaved`, `NeverTakeRefused`).
    /// A 401 refuses the login whatever the refresh it started does after
    /// (`checkFailed`, the answer `refuse_unrenewed`).
    fn concludeSignIn(r: *Runtime, i: usize, how: SignInEnd) !void {
        if (!r.confirmingLogin(i)) return;
        const name = r.resolved.servers[i].name;
        switch (how) {
            .accepted, .unchecked => {
                if (how == .unchecked) debug_trace.logf("mcp", "MCP login kept server={s} reason=the check request didn't show whether the server takes the token", .{name});
                try r.saveSignedIn(i);
                r.endLogin(i);
                r.signInEnded(if (how == .accepted) .{ .signed_in = name } else .{ .signed_in_unchecked = name }, .none);
            },
            .refused => |reason| {
                debug_trace.logf("mcp", "MCP new login dropped server={s} reason=server refused the new login status=401 error={s}", .{ name, logCode(reason.code) });
                // The words first: the reason can borrow the engine's, and forgetting the login ends that.
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                defer arena.deinit();
                const words = (login_words.refusal(arena.allocator(), name, reason, .new) catch null) orelse "the server refused the new login";
                var buffer: [login_words.max_failure_bytes]u8 = undefined;
                const text = fmt_rt.bufPrint(&buffer, "{s}", .{words}) catch words[0..@min(words.len, buffer.len)];
                r.engine.discardLogin(name) catch |err| debug_trace.logf("mcp", "MCP new login not forgotten server={s} err={s}", .{ name, @errorName(err) });
                // Nothing was saved, so there is nothing to say beyond the sign-in's failure.
                r.setLoginFlags(i, .{ .needs_login = true, .refused_new_ms = r.nowMs() });
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = text } }, .{ .login = reason.kind });
                r.endToolWaiters(i, .needs_login);
            },
        }
    }

    /// The request that checks server `i`'s new login failed, and the server didn't say it needs
    /// a login. A 401 to the new token still refused it when the refresh that 401 started then got
    /// no usable answer (a 5xx, a 429, none): the engine holds that 401, so the sign-in ends
    /// refused with the server's words and nothing saved, as if the refresh had never run
    /// (`tests/tla/mcp_host/SignIn.tla` `RefusedNeverSaved`, answer `refuse_unrenewed`). With no 401
    /// held, the server was never heard on the token: a 5xx, a drop, a timeout, or a refresh that
    /// failed before anything was sent. The login is kept, with a note.
    fn checkFailed(r: *Runtime, i: usize) !void {
        const name = r.resolved.servers[i].name;
        const rejected = r.engine.loginRejected(name) orelse return r.concludeSignIn(i, .unchecked);
        debug_trace.logf("mcp", "MCP login check ended without an answer but the server had refused the token server={s} status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
        try r.concludeSignIn(i, .{ .refused = .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description } });
    }

    /// The login task: waits for the browser, then hands its address to the owner.
    fn awaitBrowser(l: *Login) std.Io.Cancelable!void {
        const r = l.runtime;
        const url = l.listener.accept(r.io, r.gpa) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                debug_trace.logf("mcp", "MCP login listener failed server={s} err={s}", .{ l.name, @errorName(err) });
                return;
            },
        };
        const req = r.gpa.create(Request) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            return;
        };
        req.* = .{
            .kind = .{ .finish_login = .{ .server = l.name, .url = url } },
            .alloc = r.gpa,
            .owned = true,
            .owned_url = url,
        };
        r.post(req) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            r.gpa.destroy(req);
        };
    }

    /// The URL went out in a notice either way.
    fn openBrowser(r: *Runtime, name: []const u8, url: []const u8) void {
        const opened = url_opener.native_opener.open(r.gpa, url) catch false;
        if (!opened) debug_trace.logf("mcp", "browser not opened for MCP login server={s}", .{name});
    }

    fn loginFor(r: *const Runtime, server: usize) ?*Login {
        for (r.logins.items) |l| if (l.server == server) return l;
        return null;
    }

    fn endLogin(r: *Runtime, server: usize) void {
        for (r.logins.items, 0..) |l, k| if (l.server == server) {
            l.group.cancel(r.io);
            l.listener.close(r.io);
            if (l.callback) |url| r.gpa.free(url);
            if (l.url) |url| r.gpa.free(url);
            r.gpa.destroy(l);
            _ = r.logins.swapRemove(k);
            return;
        };
    }

    fn expireLogins(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logins.items.len) {
            const l = r.logins.items[k];
            if (l.deadline_ms > now) {
                k += 1;
                continue;
            }
            const name = r.resolved.servers[l.server].name;
            if (l.confirming) {
                // The engine's own timeouts should have ended it; the sign-in doesn't wait longer. It
                // ends as any failed check does: refused when the engine holds a 401 for the token (a
                // refresh or a retry that 401 started is still pending), else kept with a note. So a
                // retry the server would accept, still waiting at this deadline, is refused too: the
                // engine keeps the first 401 until a request carrying the token is answered, and fx
                // saves no login the server refused and has not accepted since. The person can sign
                // in again.
                debug_trace.logf("mcp", "MCP login check ended server={s} reason=no answer in time", .{name});
                r.checkFailed(l.server) catch |err| {
                    debug_trace.logf("mcp", "MCP login not concluded server={s} err={s}", .{ name, @errorName(err) });
                    r.endLogin(l.server);
                };
                continue;
            }
            r.engine.cancelSignIn(name) catch {};
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = "the browser didn't come back within 5 minutes" } }, .{ .host = .browser_timeout });
            r.endLogin(l.server);
        }
    }

    /// Logouts whose revocation was answered, or waited for long enough.
    fn endLogouts(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            const name = r.resolved.servers[l.server].name;
            const on_its_way = r.engine.revoking(name);
            if (l.deadline_ms > now and on_its_way) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, sentEnd(r.engine.revocationAnswer(name), on_its_way));
        }
    }

    /// How a logout's revocation ended: `answer` is the server's status, when
    /// it answered, and `on_its_way` whether the request is still being sent.
    fn sentEnd(answer: ?u16, on_its_way: bool) kept_sign_outs.SentEnd {
        if (answer) |status| if (status >= 200 and status < 300) return .confirmed;
        return if (on_its_way) .unanswered else .refused;
    }

    /// Ends a logout that waited for its revocation. A confirmed one forgets
    /// its kept sign-out; any other leaves it kept to send again later
    /// (`kept_sign_outs.endSent`).
    fn endLogout(r: *Runtime, l: PendingLogout, end: kept_sign_outs.SentEnd) void {
        if (end == .confirmed) l.request.logout_revocation = .confirmed;
        if (l.kept) |kept| {
            kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, end, l.request.logout_failed_lease);
            l.request.logout_retry_later = end != .confirmed;
            kept.deinit(r.gpa);
        }
        r.finish(l.request, .ok);
    }

    fn onEvent(r: *Runtime, event: engine.Event) !void {
        const found = r.serverIndex(event.server);
        const i = found orelse {
            // A call's end still ends the call when the server it named is
            // already gone: a reload that dropped the server ran first, and
            // the shared adapter made this end as it dropped the slot
            // (`shared_servers.zig` `remove`). Nothing else reaches here.
            if (event.kind == .called) return r.onCalled(event.kind.called, null);
            return;
        };
        switch (event.kind) {
            // A failed attempt ends the waits for tools with its reason; the
            // engine keeps trying, so a later request may still get them.
            .phase => |phase| if (explainsFailure(phase)) {
                r.endToolWaiters(i, .failed);
                // The request that checks a new login failed to get an answer. Not a refusal,
                // unless the server's 401 stands (`checkFailed`).
                try r.checkFailed(i);
            },
            .called => |c| try r.onCalled(c, i),
            .progress => |p| {
                const req = r.calls.get(p.call) orelse return;
                if (req.progress == null) return;
                const message = if (p.message) |m| try r.gpa.dupe(u8, m) else null;
                r.mutex.lockUncancelable(r.io);
                defer r.mutex.unlock(r.io);
                // Only the latest waits for the caller.
                if (req.note) |old| if (old.message) |m| r.gpa.free(m);
                req.note = .{ .progress = p.progress, .total = p.total, .message = message };
            },
            .input => |q| {
                const req = r.calls.get(q.call) orelse return r.cancelCall(q.call);
                if (req.asker == null) {
                    // Nobody can answer, so the call ends as one fx could not
                    // give input to: a cancel answer would let the server go on
                    // with nothing the user chose. A shared server runs in an
                    // owner that declares every question UI its sessions can
                    // show, so this is also how a session without a UI answers
                    // a request it could not have made itself.
                    debug_trace.logf("mcp", "MCP input request declined server={s} reason=no question UI", .{event.server});
                    req.declined = true;
                    return r.cancelCall(q.call);
                }
                var pending = r.inputQuestion(i, q.call, q.requests) catch |err| {
                    try r.cancelCall(q.call);
                    return err;
                };
                if (!r.offer(req, pending)) {
                    pending.deinit(r.gpa);
                    req.declined = true;
                    try r.cancelCall(q.call);
                }
            },
            .server => |s| try r.onServer(i, event.server, s),
            .stopped_idle => debug_trace.logf("mcp", "MCP server stopped while idle server={s} idle_ms={d}", .{ event.server, r.options.idle_ms }),
        }
    }

    /// Ends one call. `i` is its server's index, or null when a reload removed
    /// the server before this end arrived: the call still ends, without the
    /// words the server's own state would have added.
    fn onCalled(r: *Runtime, c: anytype, i: ?usize) !void {
        const entry = r.calls.fetchRemove(c.call) orelse {
            if (i) |index| r.releaseRequired(index);
            return;
        };
        const req = entry.value;
        var result = copyCall(r.gpa, req.alloc, c) catch |err| {
            if (i) |index| r.releaseRequired(index);
            return r.finish(req, .{ .failed = err });
        };
        if (req.declined and result == .ended and result.ended.outcome == .cancelled) result.ended.outcome = .unsupported_input;
        if (i) |index| {
            // fx dropped the reply, and a stdio server with it: the
            // server didn't go away by itself.
            if (c.oversized and result == .ended) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call reply dropped server={s} transport={s} reason=too_large", .{ s.name, @tagName(s.transport) });
                result.ended.why = if (s.transport == .stdio)
                    "its reply was larger than fx reads in one message, so fx restarted the server"
                else
                    "its reply was larger than fx reads in one message, so fx dropped it";
                result.ended.too_large = if (s.transport == .stdio) .restarted else .dropped;
            }
            if (result == .ended and result.ended.outcome == .transport_failed) {
                const down = if (r.enginePhase(index)) |p| explainsFailure(p) else false;
                if (down) result.ended.why = r.failureText(req.alloc, index) catch null;
            }
            // The server sent something fx could not read: a 2xx body that is no JSON-RPC message,
            // or a line that no request named, whose grace ran out. Nothing of it is logged,
            // only its length.
            if (result == .ended and result.ended.outcome == .malformed and (c.refused_body or c.refused_bytes > 0)) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call ended server={s} transport={s} code=malformed reason={s} bytes={d}", .{ s.name, @tagName(s.transport), if (c.refused_body) "unreadable_body" else "unreadable_line", c.refused_bytes });
            }
            // A lost call logs its reason and whether the link restarted; an oversized one logged above.
            if (c.outcome == .lost and !c.oversized) {
                const s = r.resolved.servers[index];
                var line_buf: [lost_call_line_max_bytes]u8 = undefined;
                // Every lost call carries its reason; `unknown` would mean a path forgot to set it.
                const why = if (c.lost_why) |w| @tagName(w) else "unknown";
                debug_trace.logf("mcp", "{s}", .{lostCallLine(&line_buf, s.name, @tagName(s.transport), why, c.protocol, c.status, c.restarted)});
            }
            if (r.holdForUrls(index, req, result)) return;
        }
        r.finish(req, .{ .call = result });
    }

    fn onServer(r: *Runtime, i: usize, name: []const u8, event: mcp.server.Event) !void {
        switch (event) {
            .tools => |t| {
                // The sign-in is announced before the listing gives up for it
                // (`src/mcp/auth/client.zig`), so this is the listing that
                // 401 ended.
                if (r.flags[i].relisting) {
                    r.flags[i].relisting = false;
                    if (!t.ok and t.needs_auth) return;
                }
                var k: usize = 0;
                while (k < r.tool_waiters.items.len) {
                    const w = r.tool_waiters.items[k];
                    if (w.server != i) {
                        k += 1;
                        continue;
                    }
                    _ = r.tool_waiters.swapRemove(k);
                    const result: Allocator.Error!ToolsResult = if (t.ok)
                        if (r.copyTools(w.request.alloc, name)) |list| .{ .tools = list } else |err| err
                    else if (t.needs_auth)
                        .needs_login
                    else if (r.lastError(w.request.alloc, i)) |why| .{ .failed = why } else |err| err;
                    r.finish(w.request, if (result) |ok| .{ .tools = ok } else |err| .{ .failed = err });
                }
                // The request that checks a new login: what the server says to
                // the new tokens ends the sign-in. A refusal comes as `auth_required`.
                if (r.confirmingLogin(i)) {
                    if (t.ok) try r.concludeSignIn(i, .accepted) else if (!t.needs_auth) try r.checkFailed(i);
                }
            },
            .failed => |why| if (r.confirmingLogin(i)) switch (why) {
                // The refusal arrives as `auth_required`.
                .needs_auth => {},
                else => try r.checkFailed(i),
            },
            .auth_required => |required| {
                // A new login waits for the answer to its check request: that answer ends the
                // sign-in, before the branch for an unreadable store below can take it.
                if (r.confirmingLogin(i)) {
                    // The server wants more scopes than the new login has: it knew the token.
                    if (required.step_up) try r.concludeSignIn(i, .accepted) else return r.concludeSignIn(i, .{ .refused = reasonOf(required, io_mod.milliTimestamp()) });
                }
                // The store this server couldn't read its login from may hold
                // it: it's read again first. While it still can't be read,
                // a sign-in couldn't be saved either, so the server is down
                // for that reason, not waiting for a sign-in. A server that
                // read its login is refused for its own reasons, below.
                if (!required.step_up and r.flags[i].unread) {
                    if (try r.pickUpLogin(i)) {
                        debug_trace.logf("mcp", "MCP saved login read again server={s} reason=the store wasn't read at the start", .{name});
                        r.flags[i].relisting = true;
                        return r.needToolsOf(name);
                    }
                    if (r.flags[i].unread) {
                        const err = r.store_unread orelse error.CredentialStoreUnreadable;
                        r.flags[i].needs_login = true;
                        r.flags[i].signed_in = false;
                        // Why the server refused is kept for when the store reads: the status
                        // says the store can't be read until then.
                        r.flags[i].login.set(reasonOf(required, io_mod.milliTimestamp()));
                        r.flags[i].reason_recorded = false;
                        sign_in_events.record(name, .needs_login, .{ .host = .store_unreadable });
                        debug_trace.logf("mcp", "MCP login not asked for server={s} reason=saved logins not read err={s}", .{ name, @errorName(err) });
                        return r.endToolWaiters(i, .failed);
                    }
                }
                // The login worked until now, and this answer refused it: a drop, said once.
                const seen = reasonOf(required, io_mod.milliTimestamp());
                // A login that only asked for more scopes still worked, so its drop is news too.
                const dropped = !r.flags[i].login.kind.dropped() and seen.kind.dropped();
                r.flags[i].needs_login = true;
                // Only a step-up keeps the login working for what it had;
                // otherwise the saved one, if any, doesn't sign anything in.
                if (!required.step_up) r.flags[i].signed_in = false;
                // A login that dropped takes the names of its tools with it, as a logout does.
                if (!required.step_up and seen.kind.dropped()) r.forgetToolNames(i);
                // A 401 to a request that carried no login says nothing new: the reason this process
                // saw, or the record of the fx that dropped the login (`sayDropReason`), stays.
                if (seen.kind != .none or r.flags[i].login.kind == .none) {
                    r.flags[i].login.set(seen);
                    r.flags[i].reason_recorded = false;
                }
                const reason = r.flags[i].login.view();
                if (required.refused) |refused| {
                    // `resent`: the refused refresh token went out before in a refresh that got no answer.
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=refresh refused status={d} error={s} resent={s}", .{ name, refused.status, refused.code, if (refused.resent) "yes" else "no" });
                } else if (required.rejected) |rejected| {
                    debug_trace.logf("mcp", "MCP login refused server={s} reason=server refused the saved login status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
                } else {
                    debug_trace.logf("mcp", "MCP login needed server={s} reason={s}", .{ name, if (required.step_up) "more scopes" else "sign-in required" });
                }
                // The record's reason that stays is in `/trace` already.
                if (r.flags[i].reason_recorded) r.notify(.{ .needs_login = name }) else r.signInEnded(.{ .needs_login = name }, .{ .login = reason.kind });
                if (dropped) r.notify(.{ .login_dropped = .{ .server = name, .reason = reason } });
                // Nothing comes until someone logs in.
                r.endToolWaiters(i, .needs_login);
            },
            .authorize => |authorize| {
                r.notify(.{ .authorize = .{ .server = name, .url = authorize } });
                for (r.logins.items) |l| if (l.server == i) {
                    // Only a return carrying this sign-in's state ends its wait.
                    l.listener.expect(r.io, authorize);
                    // Out of memory, a login asked for again just doesn't show it.
                    if (r.gpa.dupe(u8, authorize)) |url| {
                        if (l.url) |old| r.gpa.free(old);
                        l.url = url;
                    } else |_| {}
                    if (l.open_browser) r.openBrowser(name, authorize);
                };
            },
            .signed_in => {
                // The engine holds the new tokens, unsaved. The server hasn't
                // taken them yet: it is asked, and its answer ends the sign-in.
                const l = r.loginFor(i) orelse {
                    try r.saveSignedIn(i);
                    return r.signInEnded(.{ .signed_in = name }, .none);
                };
                l.confirming = true;
                l.deadline_ms = r.nowMs() + confirm_wait_ms;
                // A list kept from an earlier login would answer without asking.
                r.reconnectOf(name) catch |err| {
                    debug_trace.logf("mcp", "MCP login check not sent server={s} err={s}", .{ name, @errorName(err) });
                    try r.concludeSignIn(i, .unchecked);
                };
            },
            .sign_in_failed => |f| {
                // The host's own end of a login (the browser's deadline, a logout, a config change) cancels the
                // engine's flow, which then reports it as cancelled: a login has one end, the host's first.
                if (r.loginFor(i) == null) return debug_trace.logf("mcp", "MCP late sign-in end dropped server={s} why={s}", .{ name, @tagName(f.why) });
                // The message can point into the callback address the login
                // holds, so it is put in words before the login goes.
                var buffer: [512]u8 = undefined;
                const reason = signInFailure(&buffer, f.why, f.message);
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .failure = f.why });
            },
            .tools_stale => _ = r.tools_epochs[i].fetchAdd(1, .release),
            // A new login's tokens are saved once the server has taken them
            // (`concludeSignIn`); a refresh meanwhile is saved with them.
            .credential => if (!r.confirmingLogin(i)) try r.saveCredential(i),
            .refresh_due => try r.refreshDue(i),
            .refresh_ended => r.endRefresh(i),
            .elicit => |x| {
                // A question in a slot means a URL that slot held is gone.
                r.dropUrlSlot(i, x.id.slot);
                if (x.required) {
                    // Listed in a call's -32042 answer: that call's `.called`
                    // comes next and takes it.
                    const params = try r.gpa.dupe(u8, x.params);
                    r.required.append(r.gpa, .{ .server = i, .need = .{ .id = x.id, .params = params } }) catch |err| {
                        r.gpa.free(params);
                        return err;
                    };
                } else {
                    // Nobody can answer: dismissed without a choice.
                    const cancel: mcp.elicitation.Answer = .{ .action = .cancel };
                    const req = r.callAsking(name) orelse {
                        debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
                        return r.answerOn(name, x.id, cancel);
                    };
                    const json = try fmt_rt.allocPrint(r.gpa, "{{\"elicitation\":{{\"method\":\"elicitation/create\",\"params\":{s}}}}}", .{x.params});
                    var pending: Pending = .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .elicit = x.id } };
                    if (!r.offer(req, pending)) {
                        pending.deinit(r.gpa);
                        return r.answerOn(name, x.id, cancel);
                    }
                }
                try r.holdUrl(i, x.id.slot, x.params);
            },
            .elicitation_complete => |slot| {
                r.urlCompleted(i, slot);
                r.endUrl(i, slot, true);
            },
            .elicit_withdrawn => |slot| {
                r.dropWithdrawn(i, slot);
                r.dropUrlSlot(i, slot);
                r.endUrl(i, slot, false);
            },
            else => {},
        }
    }

    /// The server withdrew its 2025 question in `slot`: one no call has shown
    /// yet is never shown. One on screen stays, and its answer is refused.
    fn dropWithdrawn(r: *Runtime, i: usize, slot: u8) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| if (req.*.question) |*q| {
            if (q.server != r.ids[i] or q.reply != .elicit or q.reply.elicit.slot != slot) continue;
            debug_trace.logf("mcp", "MCP question dropped server={s} reason=withdrawn before it was shown", .{r.resolved.servers[i].name});
            q.deinit(r.gpa);
            req.*.question = null;
            return;
        };
    }

    /// Keeps a 2025 URL question's id, which its completion names.
    fn holdUrl(r: *Runtime, i: usize, slot: u8, params: []const u8) !void {
        if (r.options.url_completions == null) return;
        var form: mcp.elicitation.Form = .{};
        const request = mcp.elicitation.parse(params, &form) catch return;
        const raw = request.elicitation_id orelse return;
        const parsed = json_decode.parseFromSlice([]const u8, r.gpa, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        const id = try r.gpa.dupe(u8, parsed.value);
        errdefer r.gpa.free(id);
        // A slot used again holds a new question.
        r.endUrl(i, slot, false);
        try r.url_questions.append(r.gpa, .{ .server = i, .slot = slot, .id = id });
    }

    /// The server completed or withdrew the URL question in `slot`.
    fn endUrl(r: *Runtime, i: usize, slot: u8, completed: bool) void {
        for (r.url_questions.items, 0..) |q, k| if (q.server == i and q.slot == slot) {
            _ = r.url_questions.swapRemove(k);
            defer r.gpa.free(q.id);
            if (completed) if (r.options.url_completions) |sink| sink.complete(.{
                .server_name = r.resolved.servers[i].name,
                .elicitation_id = q.id,
                .connection_generation = 0,
                .client_generation = 0,
                .auth_generation = 0,
            });
            return;
        };
    }

    /// A 2025 server's -32042 answer listed URLs the user must open first: a
    /// call that can ask is held for them, and asked. False when it ends now.
    fn holdForUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) bool {
        const listed = for (r.required.items) |q| {
            if (q.server == i) break true;
        } else false;
        if (!listed) return false;
        const name = r.resolved.servers[i].name;
        if (req.asker == null or result != .failure or result.failure.code != url_elicitation_required) {
            debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
            r.releaseRequired(i);
            return false;
        }
        r.holdUrls(i, req, result) catch |err| {
            logUrlCallEnded(name, "hold", err);
            r.unhold(req);
            r.releaseRequired(i);
            return false;
        };
        return true;
    }

    fn holdUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) Allocator.Error!void {
        try r.held.ensureUnusedCapacity(r.gpa, 1);
        req.url_server = i;
        r.held.appendAssumeCapacity(req);
        var k: usize = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            try req.urls.append(r.gpa, r.required.items[k].need);
            _ = r.required.orderedRemove(k);
        }
        req.url_failure = result;
        try r.askUrls(req, .consent);
    }

    /// Offers a held call's URLs to its caller: for consent, or with the
    /// call's signal while the server completes them.
    fn askUrls(r: *Runtime, req: *Request, phase: @FieldType(Request, "url_phase")) Allocator.Error!void {
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        // An allocating writer fails only when allocation does.
        out.writer.writeByte('{') catch return error.OutOfMemory;
        // A key per URL, "a" on: a call holds at most one per engine slot.
        for (req.urls.items, 0..) |need, n| {
            if (n > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            const key = [_]u8{ '"', 'a' + @as(u8, @intCast(n)), '"' };
            out.writer.writeAll(&key) catch return error.OutOfMemory;
            out.writer.writeAll(":{\"method\":\"elicitation/create\",\"params\":") catch return error.OutOfMemory;
            out.writer.writeAll(need.params) catch return error.OutOfMemory;
            out.writer.writeByte('}') catch return error.OutOfMemory;
        }
        out.writer.writeByte('}') catch return error.OutOfMemory;
        const pending: Pending = .{
            .name = r.resolved.servers[req.url_server].name,
            .server = r.ids[req.url_server],
            .json = try out.toOwnedSlice(),
            .version = r.versionCopy(req.url_server),
            .reply = if (phase == .consent) .{ .url_consent = req } else .{ .url_wait = req },
        };
        r.mutex.lockUncancelable(r.io);
        // A question the call left unasked ended with that call.
        var stale = req.question;
        req.question = pending;
        r.mutex.unlock(r.io);
        if (stale) |*p| p.deinit(r.gpa);
        req.url_phase = phase;
    }

    fn isHeld(r: *const Runtime, req: *Request) bool {
        return std.mem.findScalar(*Request, r.held.items, req) != null;
    }

    /// Ends a held call with its -32042 answer, or with `result`.
    fn endHeld(r: *Runtime, req: *Request, result: ?Request.Outcome) void {
        const failure: Request.Outcome = if (req.url_failure) |f| .{ .call = f } else .{ .failed = error.Cancelled };
        r.unhold(req);
        r.finish(req, result orelse failure);
    }

    /// Takes a call off the held list and lets go of its URLs. A waiting
    /// question still on screen closes as Cancel.
    fn unhold(r: *Runtime, req: *Request) void {
        if (std.mem.findScalar(*Request, r.held.items, req)) |k| _ = r.held.orderedRemove(k);
        const name = r.resolved.servers[req.url_server].name;
        for (req.urls.items) |need| {
            // One still shown is dismissed; the engine refuses the rest.
            if (!need.dropped and !need.seen) r.answerOn(name, need.id, .{ .action = .cancel }) catch {};
            r.gpa.free(need.params);
        }
        req.urls.clearAndFree(r.gpa);
        if (req.url_phase == .waiting) {
            req.url_signal.status.store(.cancelled, .release);
            req.url_signal.wake.store(true, .release);
        }
        req.url_phase = .none;
    }

    /// The user opened every URL, and the server completed them or the user
    /// chose Retry: the call goes again, as a new request.
    fn callAgain(r: *Runtime, req: *Request) void {
        const failure = req.url_failure orelse CallResult{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } };
        req.url_failure = null;
        r.unhold(req);
        r.send(req, req.url_server) catch |err| {
            logUrlCallEnded(r.resolved.servers[req.url_server].name, "again", err);
            r.finish(req, .{ .call = failure });
        };
    }

    /// Sends a call to server `i`'s engine and waits for its `.called`.
    fn send(r: *Runtime, req: *Request, i: usize) !void {
        const c = req.kind.call;
        // Room first: a call the engine took must have its waiter.
        try r.calls.ensureUnusedCapacity(r.gpa, 1);
        const handle_ = try r.callOnServer(r.resolved.servers[i].name, c.tool, c.arguments);
        if (req.observation) |call_| call_.engineRequest(handle_);
        r.calls.putAssumeCapacity(handle_, req);
    }

    /// URLs a -32042 answer listed that no call holds: dismissed.
    fn releaseRequired(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.required.items.len) {
            const q = r.required.items[k];
            if (q.server != i) {
                k += 1;
                continue;
            }
            _ = r.required.orderedRemove(k);
            // A question this session can no longer show is answered with a
            // cancel; say when that answer didn't go, since the server keeps
            // the slot until it is.
            r.answerOn(r.resolved.servers[i].name, q.need.id, .{ .action = .cancel }) catch |err| {
                debug_trace.logf("mcp", "MCP required question cancel not sent server={s} err={s}", .{ r.resolved.servers[i].name, @errorName(err) });
            };
            r.gpa.free(q.need.params);
        }
    }

    /// The URL a held call has in `slot` can't complete any more: another
    /// question took the slot, or the server withdrew it.
    fn dropUrlSlot(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            for (req.urls.items) |*need| if (need.id.slot == slot and !need.seen) {
                need.dropped = true;
            };
        };
    }

    /// The server completed the URL in `slot`: a held call counts it, and
    /// once every URL it waits for has come, its waiting question closes.
    fn urlCompleted(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            var all = true;
            for (req.urls.items) |*need| {
                if (need.id.slot == slot and !need.dropped) need.seen = true;
                all = all and need.seen;
            }
            if (all and req.url_phase == .waiting) {
                req.url_signal.status.store(.completed, .release);
                req.url_signal.wake.store(true, .release);
            }
        };
    }

    fn saveCredential(r: *Runtime, i: usize) !void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        // The credential grows as it is written, so each block its growth gives back, and the last, are wiped.
        var wiping: secret.Wiping = .init(r.gpa);
        var out: std.Io.Writer.Allocating = .init(wiping.allocator());
        defer out.deinit();
        if (try r.engine.saveCredential(s.name, &out.writer)) {
            // A refresh's save is its last step under the refresh lock.
            for (r.refreshes.items) |*f| if (f.server == i) if (f.lock) |*l| l.restamp();
            if (r.ensureCredentialStore().put(r.gpa, s.credentialKey(), out.written())) {
                // Only a saved login is this process's own; one that wasn't
                // leaves the store's as it was, for a refusal to remove.
                r.flags[i].tried = credentials.digest(out.written());
                r.flags[i].not_saved = false;
            } else |err| {
                debug_trace.logf("mcp", "MCP credential not saved server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.flags[i].not_saved) return;
                r.flags[i].not_saved = true;
                var buf: [credentials.refusal_text_bytes]u8 = undefined;
                r.signInEnded(.{ .not_saved = .{ .server = s.name, .reason = r.ensureCredentialStore().writeFailure(&buf, err) } }, .{ .host = .store_write_failed });
            }
        } else {
            // The tokens are gone, so this process is signed out whatever
            // the store holds.
            r.flags[i].signed_in = false;
            const own = r.flags[i].tried orelse return debug_trace.logf("mcp", "MCP login dropped server={s} saved=none", .{s.name});
            // Why it went is recorded with it, so another fx and the next run say so.
            const why = reasonOf(try r.engine.lostLogin(s.name), io_mod.milliTimestamp());
            // Only this process's own login goes: one another fx saved since
            // stays, for the next request to take.
            const removed = r.ensureCredentialStore().removeIfSame(r.gpa, s.credentialKey(), own, why) catch |err| {
                return debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
            };
            debug_trace.logf("mcp", "MCP login dropped server={s} saved={s}", .{ s.name, if (removed) "removed" else "not removed, another fx saved a newer one or logged out" });
        }
    }

    // ---- reload ----

    /// The owner's side of `reload`. Everything that can fail comes first,
    /// the engine's own reload last; a server the reload drops is torn down
    /// only after that, so a reload that fails leaves every server running
    /// as it was, with its calls, waiters, sign-in, and shared slot.
    fn applyReload(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) !Reloaded {
        // The resolved configs hold each server's headers, such as a bearer
        // token from the environment.
        var scratch_wiping: secret.Wiping = .init(r.gpa);
        var scratch: std.heap.ArenaAllocator = .init(scratch_wiping.allocator());
        defer scratch.deinit();
        const s = scratch.allocator();
        const next = try config.resolve(s, configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = next.servers.len;
        const routing = r.options.share != null and r.shared != null;
        // What a caller reads after the reload: the servers, and which kept running.
        const arena = r.arena.allocator();
        const kept_servers = try config.keepServers(arena, next.servers, r.resolved.servers);
        const shared = try arena.dupe(bool, next.shared);
        // With sharing, the runtime keeps the configs the local engine runs,
        // and each shared server's own config goes to the owner.
        const kept_next_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, next.engine) else &.{};
        const kept = try arena.alloc(bool, n);
        @memset(kept, false);
        const kept_shared = try s.alloc(bool, n);
        @memset(kept_shared, false);
        var dropped = false;
        // The configs the local engine takes after the reload, and the server
        // each of its slots runs.
        var local_configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_configs.deinit(s);
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(s);
        // The shared slots the reload drops, by server name.
        var gone_shared: std.ArrayList([]const u8) = .empty;
        if (routing) {
            const sh = &r.shared.?;
            // A shared server keeps its slot while its name and launch config
            // are the same.
            for (next.servers, 0..) |server, j| {
                if (!next.shared[j]) continue;
                const key = sh.keyOf(server.name) orelse continue;
                const c = kept_next_engine[std.mem.findScalar(usize, next.engine_server, j) orelse continue];
                if (std.mem.eql(u8, &key, &share_key.ofMod(c, server.mod_name))) kept_shared[j] = true;
            }
            // Any other slot goes, once the engine took the new list: its key
            // changed, it was removed, or it is no longer shared.
            var k: usize = sh.slots.items.len;
            while (k > 0) {
                k -= 1;
                const slot = sh.slots.items[k];
                var keep = false;
                for (next.servers, kept_shared) |server, keep_now| {
                    if (keep_now and std.mem.eql(u8, server.name, slot.name)) keep = true;
                }
                if (!keep) try gone_shared.append(s, slot.name);
            }
            for (kept_next_engine, next.engine_server) |c, j| {
                if (next.shared[j]) continue;
                try local_configs.append(s, c);
                try local_servers.append(s, j);
            }
            for (kept_next_engine, next.engine_server) |c, j| kept[j] = if (next.shared[j]) kept_shared[j] else r.engine.keeps(c);
            var adds: usize = 0;
            for (next.engine_server) |j| adds += @intFromBool(next.shared[j] and !kept_shared[j]);
            try sh.reserve(adds);
        } else {
            try local_configs.appendSlice(s, next.engine);
            try local_servers.appendSlice(s, next.engine_server);
            for (next.engine, next.engine_server) |c, j| kept[j] = r.engine.keeps(c);
        }
        const engine_server = try arena.dupe(usize, local_servers.items);
        const engine_configs: []mcp.engine.Config = if (routing) try arena.dupe(mcp.engine.Config, local_configs.items) else &.{};
        // Each new server's old index, and each old one's new index, for the
        // servers that keep running as they were.
        const from = try s.alloc(?usize, n);
        for (next.servers, kept, from) |server, k, *f| f.* = if (k) r.serverIndex(server.name) else null;
        const to = try s.alloc(?usize, r.resolved.servers.len);
        @memset(to, null);
        for (from, 0..) |f, j| if (f) |i| {
            to[i] = j;
        };
        const flags = try r.gpa.alloc(Flags, n);
        errdefer r.gpa.free(flags);
        const ids = try r.gpa.alloc(u64, n);
        errdefer r.gpa.free(ids);
        const epochs = try r.gpa.alloc(std.atomic.Value(u64), n);
        errdefer r.gpa.free(epochs);
        for (from, flags, ids, epochs) |f, *flag, *id, *epoch| {
            flag.* = if (f) |i| r.flags[i] else .{};
            id.* = if (f) |i| r.ids[i] else r.newId();
            epoch.* = .init(if (f) |i| r.tools_epochs[i].load(.acquire) else 0);
        }

        // Whether each call on a server the reload drops went out to it, read
        // now: the engine's reload forgets the calls of the servers it drops.
        var went_out: std.ArrayList(engine.Handle) = .empty;
        for (r.resolved.engine_server) |i| if (to[i] == null) {
            var it = r.calls.iterator();
            while (it.next()) |entry| {
                const handle_ = entry.key_ptr.*;
                if (std.mem.eql(u8, entry.value_ptr.*.kind.call.server, r.resolved.servers[i].name) and r.callSentOf(handle_)) try went_out.append(s, handle_);
            }
        };
        try r.pin_tracker.prepare(r.gpa, r.io, mod_pins, mods_root, local_configs.items, local_servers.items, next.servers, &r.engine);
        errdefer r.pin_tracker.rollback(r.gpa);
        // The engine copies what it keeps; the rest goes with `scratch`.
        try r.engine.reload(local_configs.items);
        r.pin_tracker.commit(r.gpa, mod_pins);

        // Nothing below fails: the reload is taken, so only now does each
        // server it drops lose its calls, waiters, sign-in, and shared slot.
        // A sign-in the reload ends is said once the statuses no longer hold
        // its server: the shell says it, and `/trace` then reads the statuses.
        var ended: std.ArrayList(EndedSignIn) = .empty;
        defer {
            for (ended.items) |*e| r.signInEnded(.{ .sign_in_failed = .{ .server = e.server, .reason = e.reason() } }, .{ .host = .config_changed });
            ended.deinit(r.gpa);
        }
        if (routing) {
            const sh = &r.shared.?;
            // A dropped shared slot's calls end as cancelled through the
            // adapter, a tool list asked of it is asked again, and the owner
            // drops this session from the key, so a server no other session
            // holds stops now.
            for (gone_shared.items) |name| {
                if (r.serverIndex(name)) |old| {
                    r.requeueToolWaiters(old);
                    r.endServerQuestions(old);
                }
                dropped = true;
                sh.remove(name);
            }
            // A shared server that had no slot, or lost it, registers again
            // here; registering with the owner waits for its first use.
            for (kept_next_engine, next.engine_server) |c, j| {
                if (!next.shared[j] or kept_shared[j]) continue;
                sh.addAssumeCapacity(kept_servers[j].name, c);
            }
        }
        for (r.resolved.engine_server) |i| if (to[i] == null) {
            dropped = true;
            r.dropServer(i, next.servers, went_out.items, &ended);
        };
        r.moveServers(to);
        r.mutex.lockUncancelable(r.io);
        const old_flags = r.flags;
        const old_ids = r.ids;
        const old_epochs = r.tools_epochs;
        r.resolved = .{ .servers = kept_servers, .shared = shared, .engine = engine_configs, .engine_server = engine_server };
        r.flags = flags;
        r.ids = ids;
        r.tools_epochs = epochs;
        r.publishLocked();
        r.mutex.unlock(r.io);
        // Other threads read the epochs only under `mutex`.
        r.gpa.free(old_flags);
        r.gpa.free(old_ids);
        r.gpa.free(old_epochs);
        var added: usize = 0;
        if (routing) {
            for (from, next.servers) |f, server| {
                if (f == null and server.held == null) added += 1;
            }
        } else {
            for (next.engine_server) |j| {
                if (from[j] == null) added += 1;
            }
        }
        for (engine_server) |j| if (from[j] == null) r.adoptSaved(j);
        var same: usize = 0;
        for (kept) |k| same += @intFromBool(k);
        debug_trace.logf("mcp", "MCP config reloaded servers={d} kept={d} fresh={d} dropped={s}", .{ n, same, added, if (dropped) "yes" else "no" });
        return .{ .kept = kept, .dropped = dropped };
    }

    /// A tool list asked of server `i` is asked again: whatever has its name
    /// after the reload answers, in the engine or in the owner.
    fn requeueToolWaiters(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            r.mutex.lockUncancelable(r.io);
            const queued = if (r.queue.append(r.gpa, w.request)) |_| true else |_| false;
            r.mutex.unlock(r.io);
            if (queued) r.engine.wake() else r.finish(w.request, .{ .failed = error.OutOfMemory });
        }
    }

    /// Old server `i` doesn't run on as it was: removed, held back, or
    /// replaced. Its calls end, as they may have run; a tool list asked of it
    /// is asked again of whatever has its name now; its sign-in, logout,
    /// refresh, and URL questions end. `next` is the servers after the reload.
    /// A sign-in that a reload ended, kept until the reload has replaced the statuses. `server` is the old
    /// server's name, which `arena` keeps until `deinit`.
    const EndedSignIn = struct {
        server: []const u8,
        words: [320]u8 = undefined,
        len: usize = 0,

        fn reason(e: *const EndedSignIn) []const u8 {
            return e.words[0..e.len];
        }
    };

    /// `went_out`: the calls that had gone out to their server before the
    /// engine's reload forgot them, so they may have run.
    fn dropServer(r: *Runtime, i: usize, next: []const config.Server, went_out: []const engine.Handle, ended: *std.ArrayList(EndedSignIn)) void {
        const name = r.resolved.servers[i].name;
        const successor: ?config.Server = for (next) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else null;
        const why = if (successor == null) "removed" else if (successor.?.held != null) "held back" else "changed";
        debug_trace.logf("mcp", "MCP server stops for a reload server={s} reason={s}", .{ name, why });
        while (r.callOn(name)) |waiting| {
            _ = r.calls.remove(waiting.handle);
            r.finish(waiting.request, .{ .call = .{ .ended = .{
                .outcome = .cancelled,
                .maybe_ran = std.mem.findScalar(engine.Handle, went_out, waiting.handle) != null,
                .timed_out = false,
                .why = "the MCP config changed, and fx stopped the server",
            } } });
        }
        r.requeueToolWaiters(i);
        if (r.loginFor(i) != null) {
            var end: EndedSignIn = .{ .server = name };
            const again: ?[]const u8 = if (successor != null and successor.?.held == null)
                fmt_rt.bufPrint(&end.words, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch null
            else
                null;
            const reason = again orelse "the MCP config changed before the browser came back";
            if (again == null) @memcpy(end.words[0..reason.len], reason);
            end.len = reason.len;
            // Out of memory, it is said now, before the statuses change.
            ended.append(r.gpa, end) catch r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(i);
        }
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            if (l.server != i) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, .unanswered);
        }
        r.endRefresh(i);
        r.endServerQuestions(i);
    }

    /// Server `i` is gone: a call it held for its 2025 URLs ends, and the URL
    /// questions it left end with it.
    fn endServerQuestions(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.held.items.len) {
            const req = r.held.items[k];
            if (req.url_server != i) {
                k += 1;
                continue;
            }
            r.endHeld(req, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false, .why = "the MCP config changed, and fx stopped the server" } } });
        }
        k = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.required.orderedRemove(k).need.params);
        }
        k = 0;
        while (k < r.url_questions.items.len) {
            if (r.url_questions.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.url_questions.swapRemove(k).id);
        }
    }

    /// Points what waits on a server that kept running at its new index;
    /// `dropServer` ended the rest.
    fn moveServers(r: *Runtime, to: []const ?usize) void {
        for (r.tool_waiters.items) |*w| w.server = to[w.server].?;
        for (r.logins.items) |l| l.server = to[l.server].?;
        for (r.logouts.items) |*l| l.server = to[l.server].?;
        for (r.refreshes.items) |*f| f.server = to[f.server].?;
        for (r.held.items) |req| req.url_server = to[req.url_server].?;
        for (r.required.items) |*q| q.server = to[q.server].?;
        for (r.url_questions.items) |*q| q.server = to[q.server].?;
    }

    /// A server a reload added signs in with the login saved for it, as
    /// `restoreCredentials` does at the start, and a store that can't be
    /// read is noted the same way (`Flags.unread`). With no login saved, the
    /// record of a drop says why it needs one, and its server isn't asked.
    fn adoptSaved(r: *Runtime, i: usize) void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        const found = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| {
            if (err != error.OutOfMemory) {
                r.store_unread = err;
                r.flags[i].unread = true;
            }
            return debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.flags[i].unread = false;
        const saved = found orelse {
            const record = r.ensureCredentialStore().droppedRecord(r.gpa, s.credentialKey()) orelse return;
            r.sayDropReason(i, record.reason());
            return;
        };
        defer secret.zeroAndFree(r.gpa, saved);
        r.engine.restoreCredential(s.name, saved) catch |err| {
            return debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.flags[i].signed_in = true;
        r.flags[i].tried = credentials.digest(saved);
    }

    /// A call still waiting on server `name`.
    fn callOn(r: *Runtime, name: []const u8) ?struct { handle: engine.Handle, request: *Request } {
        var it = r.calls.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.kind.call.server, name)) return .{ .handle = entry.key_ptr.*, .request = entry.value_ptr.* };
        }
        return null;
    }

    fn serverById(r: *const Runtime, id: u64) ?usize {
        return std.mem.findScalar(u64, r.ids, id);
    }

    fn newId(r: *Runtime) u64 {
        defer r.next_id += 1;
        return r.next_id;
    }

    fn shutdown(r: *Runtime) void {
        while (r.logins.items.len > 0) {
            // Only a config change ends a host while it signs in: the
            // shell's "Signing in" clears, and it says why.
            const server = r.logins.items[0].server;
            const name = r.resolved.servers[server].name;
            var buf: [320]u8 = undefined;
            const reason = fmt_rt.bufPrint(&buf, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch
                "the MCP config changed before the browser came back; sign in again";
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(server);
        }
        // A shared call still waiting ends as cancelled: the owner is told,
        // and its request ends as a stopped one, like a local call's.
        if (r.shared) |*s| {
            var waiting = r.calls.iterator();
            while (waiting.next()) |entry| if (s.owns(entry.key_ptr.*)) s.cancel(entry.key_ptr.*);
        }
        var it = r.calls.valueIterator();
        while (it.next()) |req| r.finish(req.*, .{ .failed = error.Stopped });
        r.calls.clearRetainingCapacity();
        while (r.held.items.len > 0) r.endHeld(r.held.items[0], .{ .failed = error.Stopped });
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.clearRetainingCapacity();
        for (r.tool_waiters.items) |w| r.finish(w.request, .{ .failed = error.Stopped });
        r.tool_waiters.clearRetainingCapacity();
        for (r.logouts.items) |l| r.endLogout(l, .unanswered);
        r.logouts.clearRetainingCapacity();
        for (r.refreshes.items) |*f| if (f.lock) |*l| l.release();
        r.refreshes.clearRetainingCapacity();
        // Requests queued after the last drain.
        _ = r.drain();
        r.flush();
        // Before the engine: the adapter's reader thread wakes it.
        if (r.shared) |*s| s.deinit();
        r.engine.deinit();
        // A retired host was replaced while fx may stay running (including when
        // loadHost returns null for zero servers), so collect its dropped mod
        // versions once its servers stop (`tests/tla/mods/ModServe.tla`
        // RemovedVersionsGo, `tests/tla/mcp_host/HostSwap.tla` Destroyed).
        r.pin_tracker.releaseAll(r.gpa, r.retired.load(.acquire));
    }

    /// Rebuilds the status snapshot from the engine.
    fn publish(r: *Runtime) Allocator.Error!void {
        var next = try r.snapshotNow();
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.installSnapshot(&next);
    }

    /// `publish` while the caller holds `mutex`, as a reload does when it replaces the server list: the statuses
    /// change in the same step, so no reader sees a status of a server the config no longer has, or misses one it
    /// added. Nothing `snapshotNow` reads takes `mutex`. Out of memory, the snapshot is left empty until the next
    /// publish, which is never a server that is gone.
    fn publishLocked(r: *Runtime) void {
        var next = r.snapshotNow() catch |err| {
            debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
            r.snapshot_arena.deinit();
            r.snapshot_arena = .init(r.gpa);
            r.snapshot = &.{};
            return;
        };
        r.installSnapshot(&next);
    }

    const Snapshot = struct { arena: std.heap.ArenaAllocator, statuses: []Status };

    /// Puts `next` in place of the snapshot; the caller holds `mutex`.
    fn installSnapshot(r: *Runtime, next: *Snapshot) void {
        r.snapshot_arena.deinit();
        r.snapshot_arena = next.arena;
        r.snapshot = next.statuses;
    }

    /// The servers' statuses as the owner sees them now, in an arena of their own. Owner thread only.
    fn snapshotNow(r: *Runtime) Allocator.Error!Snapshot {
        var next_arena: std.heap.ArenaAllocator = .init(r.gpa);
        errdefer next_arena.deinit();
        const a = next_arena.allocator();
        const out = try a.alloc(Status, r.resolved.servers.len);
        for (r.resolved.servers, out, 0..) |s, *o, i| {
            o.* = .{ .name = s.name, .source = s.source, .mod_name = s.mod_name, .transport = s.transport, .target = s.url orelse s.command, .state = .idle, .missing = s.missing };
            if (s.held) |h| {
                o.state = switch (h) {
                    .disabled => .disabled,
                    .waiting_for_approval => .waiting_for_approval,
                    .rejected => .rejected,
                    .unsupported => .unsupported,
                    .missing_env => .missing_env,
                    .invalid_env => .invalid_env,
                };
                continue;
            }
            const st = r.statusOf(i) orelse continue;
            o.state = State.ofPhase(st.phase);
            // Once a start was seen, its own outcome says whether the command runs.
            if (st.phase != .idle) r.flags[i].command_missing = false;
            o.command_missing = r.flags[i].command_missing;
            o.keeps_failing = noteKeepsFailing(&r.flags[i].attempts, st.phase);
            o.version = if (st.version) |v| try a.dupe(u8, v) else null;
            o.tools = st.tools;
            o.tools_known = st.tools_known;
            // The engine keeps its last failure; it explains a server that is
            // down, not one that is back or stopped to wait for a sign-in.
            o.last_error = if (explainsFailure(st.phase)) try r.failureText(a, i) else null;
            // A shared server runs in the owner, which keeps no sign-in state
            // for this session: a login there belongs to no session.
            const on_owner = if (r.shared) |*sh| sh.has(s.name) else false;
            if (on_owner) o.share_key = r.shared.?.keyOf(s.name);
            if (!on_owner) {
                o.needs_login = r.flags[i].needs_login;
                o.signed_in = r.flags[i].signed_in;
                o.signing_in = r.loginFor(i) != null;
                if (try r.unreadText(a, i)) |why| {
                    o.state = .failed;
                    o.keeps_failing = false;
                    o.needs_login = false;
                    o.last_error = why;
                }
                if (o.needs_login) {
                    o.reason = try login_words.copy(a, r.flags[i].login.view());
                    // Why it needs one is what `last_error` says, for every surface that shows it.
                    const at = if (o.reason.at_ms) |ms| local_time.local(ms) else null;
                    if (try login_words.errorText(a, s.name, o.reason, at)) |text| o.last_error = text;
                }
            }
            // The engine lends the words until its next refusal.
            if (o.state == .ready and !o.needs_login) {
                o.tools_error = if (st.list_refusal) |words| try a.dupe(u8, words) else null;
                o.tools_unavailable = if (o.tools_error != null) st.list_unavailable else 0;
            }
            if (o.state == .ready) {
                o.tools_pending = st.tools_pending;
                o.dropped = st.dropped;
            }
            // The tools it counts are the ones it lists and the model gets: the host's reading keeps them. An idle
            // server says the count its ready row said.
            if (o.state == .ready or (o.state == .idle and o.tools_known)) {
                if (r.hostReading(i, s.name)) |read| {
                    if (o.state == .ready) o.dropped.merge(read.dropped);
                    o.tools = read.kept;
                }
            }
            if (r.instructionsOf(s.name)) |t| o.instructions = try a.dupe(u8, t);
        }
        return .{ .arena = next_arena, .statuses = out };
    }

    fn waitMs(r: *const Runtime) u32 {
        var wait: i64 = idle_wait_ms;
        const now = r.nowMs();
        for (r.logins.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.logouts.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.refreshes.items) |f| if (!f.sent) {
            wait = @min(wait, refresh_retry_ms);
        };
        if (r.waitsForRetired() or r.holding) wait = @min(wait, retiring_wait_ms);
        // The next try to join a shared owner again after it went away.
        if (r.shared) |*s| if (s.waitMs()) |heal_ms| {
            wait = @min(wait, heal_ms);
        };
        return @intCast(wait);
    }

    fn nowMs(r: *const Runtime) i64 {
        return std.Io.Clock.awake.now(r.io).toMilliseconds();
    }

    /// Hands `result` to the waiting caller, or frees a request the owner posted.
    fn finish(r: *Runtime, req: *Request, result: Request.Outcome) void {
        if (req.owned) {
            if (req.owned_url) |url| r.gpa.free(url);
            switch (req.kind) {
                .answer => |*a| {
                    a.pending.deinit(r.gpa);
                    if (a.json) |json| r.gpa.free(json);
                },
                else => {},
            }
            return r.gpa.destroy(req);
        }
        // A question the caller hadn't taken goes with the call.
        r.mutex.lockUncancelable(r.io);
        var question = req.question;
        req.question = null;
        r.mutex.unlock(r.io);
        if (question) |*p| p.deinit(r.gpa);
        req.result = result;
        r.finished.append(r.gpa, req) catch req.done.set(r.io);
    }

    /// Leaves `pending` for the call's thread to ask; false when one waits.
    fn offer(r: *Runtime, req: *Request, pending: Pending) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (req.question != null) return false;
        req.question = pending;
        return true;
    }

    /// A call on server `name` that can ask the user and isn't asking yet.
    fn callAsking(r: *Runtime, name: []const u8) ?*Request {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| {
            if (req.*.asker == null or req.*.question != null) continue;
            if (std.mem.eql(u8, req.*.kind.call.server, name)) return req.*;
        }
        return null;
    }

    /// Keeps the round's requests for the question UI and the answer, as copies of the slices the engine read.
    fn inputQuestion(r: *Runtime, i: usize, call_handle: engine.Handle, requests: []const mcp.mrtr.Request) Allocator.Error!Pending {
        const kept = try keepRequests(r.gpa, requests);
        errdefer kept.free(r.gpa);
        const json = try r.gpa.alloc(u8, 0);
        return .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .input = .{ .call = call_handle, .requests = kept.requests, .bytes = kept.bytes } } };
    }

    fn versionCopy(r: *Runtime, i: usize) ?[]u8 {
        const version = (r.statusOf(i) orelse return null).version orelse return null;
        return r.gpa.dupe(u8, version) catch null;
    }

    fn notify(r: *Runtime, notice: Notice) void {
        if (r.options.notify) |n| n.notice(n.context, notice);
    }

    /// Tells the surface that server `server`'s tool `tool` got no name.
    pub fn noticeToolLeftOut(r: *Runtime, server: []const u8, tool: []const u8) void {
        r.notify(.{ .tool_left_out = .{ .server = server, .tool = tool } });
    }

    /// A sign-in's end: kept for `/trace` first (`sign_in_events`), so what the shell then
    /// says is already in the report.
    fn signInEnded(r: *Runtime, notice: Notice, reason: sign_in_events.Reason) void {
        if (signInEvent(notice)) |event| sign_in_events.record(event.server, event.kind, reason);
        r.notify(notice);
    }

    /// Server `i` needs a login, and says why another fx dropped the last one, as
    /// its record of the drop gives (`dropped_logins`). Every path that reads a
    /// record into the server's flags comes here, so `/trace` names that reason
    /// as the server's newest sign-in event, once, whether or not a request
    /// follows (`reason_recorded`).
    fn sayDropReason(r: *Runtime, i: usize, why: login_words.Reason) void {
        const said = r.flags[i].reason_recorded and r.flags[i].login.kind == why.kind;
        r.flags[i].needs_login = true;
        r.flags[i].login.set(why);
        if (said) return;
        sign_in_events.record(r.resolved.servers[i].name, .needs_login, .{ .login = why.kind });
        r.flags[i].reason_recorded = true;
    }

    fn serverIndex(r: *const Runtime, name: []const u8) ?usize {
        for (r.resolved.servers, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }

    /// A server the engine runs, by name.
    fn engineServer(r: *const Runtime, name: []const u8) ?usize {
        const i = r.serverIndex(name) orelse return null;
        return if (r.resolved.servers[i].held == null) i else null;
    }

    // ---- which side runs a server ----
    //
    // A shared server runs in the owner (`shared_servers.zig`), not in this
    // runtime's engine, so every engine call it can reach goes through one of
    // these and is sent there instead.

    fn needToolsOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        r.takeLoginBeforeFirstStart(name);
        if (r.shared) |*s| if (s.has(name)) {
            s.needTools(name) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.needTools(name);
            };
            return;
        };
        return r.engine.needTools(name);
    }

    /// Before server `name` first starts, it takes the newest saved login: the logins fx read when it started may be
    /// older, since a server now starts when something first needs it, which can be long after the launch, and
    /// another fx may have signed in meanwhile (`pickUpLogin`). A server that started before has its own login.
    fn takeLoginBeforeFirstStart(r: *Runtime, name: []const u8) void {
        const i = r.serverIndex(name) orelse return;
        const attempts = r.flags[i].attempts;
        if (attempts.failed or attempts.ready) return;
        const st = r.statusOf(i) orelse return;
        if (st.phase != .idle or st.tools_known) return;
        _ = r.pickUpLogin(i) catch |err| {
            debug_trace.logf("mcp", "MCP saved login not read before the first start server={s} err={s}", .{ name, @errorName(err) });
        };
    }

    /// What the host's reading makes of server `name`'s list now, read again only when the list changed: the tools it
    /// keeps and the ones it leaves out. Null when the list can't be read now, or the count ran out of memory, which
    /// the next snapshot tries again.
    fn hostReading(r: *Runtime, i: usize, name: []const u8) ?dropped_tools.Reading {
        const list = r.toolListOf(name) catch return null;
        const key = list.fingerprint();
        const flags = &r.flags[i];
        if (flags.dropped_key == key) return flags.read_here;
        flags.read_here = dropped_tools.reading(r.gpa, list) catch |err| {
            debug_trace.logf("mcp", "MCP left-out tools not counted server={s} err={s}", .{ name, @errorName(err) });
            flags.dropped_key = null;
            return null;
        };
        flags.dropped_key = key;
        return flags.read_here;
    }

    fn toolListOf(r: *Runtime, name: []const u8) engine.Error!*const mcp.tools.List {
        if (r.shared) |*s| if (s.has(name)) return s.toolList(name);
        return r.engine.toolList(name);
    }

    fn callOnServer(r: *Runtime, name: []const u8, tool: []const u8, arguments: ?[]const u8) (engine.Error || shared_servers.Error)!engine.Handle {
        r.takeLoginBeforeFirstStart(name);
        if (r.shared) |*s| if (s.has(name)) {
            const handle_ = s.call(name, tool, arguments) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.call(name, tool, arguments);
            };
            return handle_;
        };
        return r.engine.call(name, tool, arguments);
    }

    fn callSentOf(r: *Runtime, handle_: engine.Handle) bool {
        if (r.shared) |*s| if (s.owns(handle_)) return s.callSent(handle_);
        return r.engine.callSent(handle_);
    }

    fn cancelCall(r: *Runtime, handle_: engine.Handle) engine.Error!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.cancel(handle_);
        return r.engine.cancel(handle_);
    }

    fn respondCall(r: *Runtime, handle_: engine.Handle, values: []const []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.respond(r.gpa, handle_, values);
        return r.engine.respond(handle_, values);
    }

    fn answerOn(r: *Runtime, name: []const u8, id: mcp.core.elicitation.Id, answer: mcp.elicitation.Answer) engine.Error!void {
        if (r.shared) |*s| if (s.has(name)) return s.answerElicitation(name, id, answer);
        return r.engine.answerElicitation(name, id, answer);
    }

    /// A server's status, from whichever side runs it; null when this runtime
    /// runs neither (a server held back before it starts).
    fn statusOf(r: *Runtime, i: usize) ?engine.Status {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.status(name);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.status(k);
    }

    fn stderrTailOf(r: *Runtime, i: usize, out: *[mcp.stdio.tail_max]u8) ?[]const u8 {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.stderrTail(name, out);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.stderrTail(k, out);
    }

    fn instructionsOf(r: *Runtime, name: []const u8) ?[]const u8 {
        if (r.shared) |*s| if (s.has(name)) return s.instructions(name);
        return r.engine.instructions(name);
    }

    fn reconnectOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.has(name)) return s.reconnect(name);
        return r.engine.reconnect(name);
    }

    /// The owner cannot run server `name` after all: it moves into this
    /// session's engine with the config it registered, and stays there until
    /// the next reload. The request that met the failure then runs here, so
    /// its caller never sees the owner's.
    fn runHere(r: *Runtime, name: []const u8) !void {
        const s = if (r.shared) |*sh| sh else return error.SharingUnavailable;
        const config_ = s.configOf(name) orelse return error.SharingUnavailable;
        const i = r.serverIndex(name) orelse return error.SharingUnavailable;
        var configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer configs.deinit(r.gpa);
        try configs.appendSlice(r.gpa, r.resolved.engine);
        try configs.append(r.gpa, config_);
        var server_indexes: std.ArrayList(usize) = .empty;
        defer server_indexes.deinit(r.gpa);
        try server_indexes.appendSlice(r.gpa, r.resolved.engine_server);
        try server_indexes.append(r.gpa, i);
        // The engine copies what it keeps, so a reload that fails changes
        // nothing here and the slot stays for the next try.
        try r.engine.reload(configs.items);
        _ = s.remove(name);
        const arena = r.arena.allocator();
        const engine_configs = try arena.dupe(mcp.engine.Config, configs.items);
        const engine_servers = try arena.dupe(usize, server_indexes.items);
        r.mutex.lockUncancelable(r.io);
        r.resolved.engine = engine_configs;
        r.resolved.engine_server = engine_servers;
        r.mutex.unlock(r.io);
        debug_trace.logf("mcp", "MCP server runs in this session server={s} reason=owner unavailable", .{name});
    }

    /// Ends the waits for server `i`'s tools: with the reason it failed, or
    /// because it needs a login.
    fn endToolWaiters(r: *Runtime, i: usize, how: enum { failed, needs_login }) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            if (how == .needs_login) {
                r.finish(w.request, .{ .tools = .needs_login });
                continue;
            }
            const why = r.lastError(w.request.alloc, i);
            r.finish(w.request, if (why) |text| .{ .tools = .{ .failed = text } } else |err| .{ .failed = err });
        }
    }

    fn enginePhase(r: *Runtime, i: usize) ?engine.Phase {
        return if (r.statusOf(i)) |st| st.phase else null;
    }

    fn lastError(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error![]u8 {
        if (try r.unreadText(alloc, i)) |why| return why;
        if (r.statusOf(i)) |st| switch (saysWhy(st.phase, st.last_error != null, st.list_refusal != null)) {
            .failure => if (try r.failureText(alloc, i)) |why| return why,
            .refusal => if (try r.refusalText(alloc, i)) |why| return why,
            .none => {},
        };
        return try alloc.dupe(u8, "the server is unavailable");
    }

    /// Why fx refused server `i`'s last tool list, in `alloc`: the words `Status.tools_error` has, so a screen, a
    /// status and what the model is told all give one reason. Null when it refused none.
    fn refusalText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        // The engine lends the words until its next refusal.
        return if (st.list_refusal) |words| try alloc.dupe(u8, words) else null;
    }

    /// Why server `i` has no login, in `alloc`, when that's because the
    /// store of saved logins couldn't be read; null otherwise. Such a server
    /// isn't asked to sign in: it's down until the store reads.
    fn unreadText(r: *const Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        if (!r.flags[i].unread or !r.flags[i].needs_login) return null;
        const err = r.store_unread orelse return null;
        const store = switch (r.options.credentials) {
            .store => |s| s,
            .detect => return null,
        };
        var buffer: [credentials.refusal_text_bytes]u8 = undefined;
        return try alloc.dupe(u8, store.readFailure(&buffer, err));
    }

    /// Why server `i` is down, in `alloc`, with what its process said when
    /// it ran over stdio: how it ended, the stdout line it wrote instead of
    /// MCP, and its last stderr lines. Null with no failure.
    fn failureText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        const why = st.last_error orelse return null;
        var tail_buf: [mcp.stdio.tail_max]u8 = undefined;
        const tail = r.stderrTailOf(i, &tail_buf);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        writeFailure(&out.writer, why, st.exit, st.stray_line, tail) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    /// Why a held-back server has no tools, in `alloc`; null when the engine runs it.
    fn heldReason(r: *const Runtime, alloc: Allocator, i: usize) ?Allocator.Error![]u8 {
        const s = r.resolved.servers[i];
        const held = s.held orelse return null;
        return switch (held) {
            .disabled => alloc.dupe(u8, "the server is disabled"),
            .waiting_for_approval => alloc.dupe(u8, "the project server is waiting for approval"),
            .rejected => alloc.dupe(u8, "the project server was rejected"),
            .unsupported => alloc.dupe(u8, if (s.transport == .sse)
                "HTTP+SSE servers are not supported"
            else
                "servers of \"type\": \"acp\" are not supported: ACP v1 defines stdio, HTTP, and SSE"),
            .missing_env => fmt_rt.allocPrint(alloc, "{s} is not set", .{s.missing orelse "a variable"}),
            .invalid_env => fmt_rt.allocPrint(alloc, "{s} holds a line break or another character a header can't carry", .{s.missing orelse "a variable"}),
        };
    }

    /// The names of the tools `copyTools` would copy, without their
    /// definitions, into `alloc`. `copyTools` traces the ones left out.
    fn copyToolNames(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
        const list = r.toolListOf(name) catch return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        for (0..list.len()) |k| {
            const tool = list.get(k);
            _ = scratch.reset(.retain_capacity);
            if (try dropped_tools.read(scratch.allocator(), tool.raw) == .left_out) continue;
            try out.append(alloc, try alloc.dupe(u8, tool.name));
        }
        return out.items;
    }

    /// The tools of server `name`'s list that the host keeps (`dropped_tools.read`), each copied into `alloc`. One it
    /// leaves out is traced here and is in no list.
    fn copyTools(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error![]Tool {
        const list = r.toolListOf(name) catch return &.{};
        var out: std.ArrayList(Tool) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        for (0..list.len()) |k| {
            const tool = list.get(k);
            _ = scratch.reset(.retain_capacity);
            switch (try dropped_tools.read(scratch.allocator(), tool.raw)) {
                .tool => {},
                .left_out => |left_out| {
                    debug_trace.logf("mcp", "MCP tool left out server={s} tool={s} err={s}", .{ name, tool.name, @errorName(left_out.err) });
                    continue;
                },
            }
            try out.append(alloc, .{ .name = try alloc.dupe(u8, tool.name), .raw = try alloc.dupe(u8, tool.raw) });
        }
        return out.items;
    }

    /// A login saved since by another fx, taken in place of asking for one;
    /// true when server `i` took it. One already had or tried is skipped,
    /// and so is a server signing in here.
    fn pickUpLogin(r: *Runtime, i: usize) !bool {
        const s = r.resolved.servers[i];
        // Only HTTP servers sign in, and a shared server is stdio: the
        // transport decides first, so this is never an assert.
        if (s.transport != .http or s.held != null or r.loginFor(i) != null) return false;
        const taken = try r.takeSaved(i);
        if (lostHeldLogin(taken, r.flags[i])) {
            try r.signOutAfterLoginGone(i);
            return false;
        }
        if (taken != .taken) {
            // No login to take. With none saved, one another fx dropped says why, when this fx doesn't know yet.
            if (whyFromRecord(taken, r.flags[i].login.kind)) {
                if (r.ensureCredentialStore().droppedRecord(r.gpa, s.credentialKey())) |record| r.sayDropReason(i, record.reason());
            }
            return false;
        }
        // A new login was just refused: the saved login back in use is the one from before it.
        // That is no sign-in, and "Signed in to NAME." after "Couldn't sign in to NAME" would be
        // false. A login another fx saved within `refusal_pickup_ms` of it is taken the same way,
        // without the notice; one saved later is a new login, and is announced.
        const after_refusal = refusalRecent(r.flags[i].refused_new_ms, r.nowMs());
        r.flags[i].needs_login = false;
        r.flags[i].login.clear();
        r.flags[i].reason_recorded = false;
        r.flags[i].signed_in = true;
        r.flags[i].refused_new_ms = null;
        if (after_refusal) {
            debug_trace.logf("mcp", "MCP saved login taken again after a refused new login server={s}", .{s.name});
            return true;
        }
        debug_trace.logf("mcp", "MCP login saved by another fx taken server={s}", .{s.name});
        r.signInEnded(.{ .signed_in = s.name }, .none);
        return true;
    }

    /// Server `i`'s refresh is due. One left over, whose end was
    /// dropped, goes first: a server refreshes once at a time.
    fn refreshDue(r: *Runtime, i: usize) !void {
        r.endRefresh(i);
        try r.refreshes.append(r.gpa, .{ .server = i, .started_ms = r.nowMs() });
        try r.tryRefresh(&r.refreshes.items[r.refreshes.items.len - 1]);
    }

    /// Under the login's refresh lock, one fx refreshes it at a time: this one
    /// takes the login another fx saved meanwhile, or refreshes its own. It
    /// waits for as long as the fx holding the lock is still refreshing;
    /// behind one that stopped (ctrl+z), or without the lock at all, it
    /// refreshes anyway.
    fn tryRefresh(r: *Runtime, f: *Refresh) !void {
        const s = r.resolved.servers[f.server];
        const store = r.ensureCredentialStore();
        if (store.tryRefreshLock(s.credentialKey())) |maybe| {
            if (maybe) |lock| {
                f.lock = lock;
            } else if (!store.refreshHolderStopped(s.credentialKey(), f.started_ms, refresh_answer_ms)) {
                return;
            } else debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=another fx stopped refreshing started={d} at={d}", .{ s.name, f.started_ms, r.nowMs() });
        } else |err| debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=no refresh lock err={s}", .{ s.name, @errorName(err) });
        f.sent = true;
        const saved = store.lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Whether it's still saved can't be told, so it's refreshed as before.
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                return r.sendRefresh(f);
            },
        };
        if (saved) |c| {
            defer secret.zeroAndFree(r.gpa, c);
            if (try r.take(f.server, c)) debug_trace.logf("mcp", "MCP refresh replaced server={s} reason=another fx refreshed", .{s.name});
        } else if (r.flags[f.server].tried != null or r.flags[f.server].replaced != null) {
            // This fx's saved login is gone, or the one its sign-in replaced.
            // Refreshing would save a login back and undo the logout that removed
            // it (`tests/tla/mcp_host/SharedLogins.tla` LogoutStays, EndedElsewhere).
            if (f.lock) |*l| l.release();
            f.lock = null;
            return r.signOutAfterLoginGone(f.server);
        }
        // Nothing goes out once a saved login replaced the refresh.
        try r.sendRefresh(f);
    }

    /// Server `i`'s login was saved and is gone: another fx logged out of it,
    /// removed the server, or dropped it. This fx signs out too. A login that
    /// still worked, even only for what it had before a step-up, says once
    /// that it dropped, for the reason the record gives. No request may follow,
    /// so the record's reason reaches `/trace` here (`sayDropReason`).
    fn signOutAfterLoginGone(r: *Runtime, i: usize) !void {
        const s = r.resolved.servers[i];
        const record = r.ensureCredentialStore().droppedRecord(r.gpa, s.credentialKey());
        if (record) |gone| {
            debug_trace.logf("mcp", "MCP login ended server={s} reason=another fx dropped it kind={s}", .{ s.name, @tagName(gone.kind) });
        } else debug_trace.logf("mcp", "MCP login ended server={s} reason=signed out in another fx", .{s.name});
        try r.engine.signOut(s.name);
        r.forgetToolNames(i);
        const was_working = !r.flags[i].login.kind.dropped();
        r.setLoginFlags(i, flagsAfterLoginGone(record));
        if (record) |gone| r.sayDropReason(i, gone.reason());
        const now = r.flags[i].login.view();
        if (was_working and now.kind.dropped()) r.notify(.{ .login_dropped = .{ .server = s.name, .reason = now } });
    }

    /// Gives server `i` the login flags `fresh`. A login changes how the server signs in, not what its
    /// connect attempts since fx loaded its config did, so `attempts` stays: one that keeps failing keeps its
    /// note. Nor does it change the list the server holds, so `names_settled` stays.
    fn setLoginFlags(r: *Runtime, i: usize, fresh: Flags) void {
        var flags = fresh;
        flags.attempts = r.flags[i].attempts;
        flags.names_settled = r.flags[i].names_settled;
        r.flags[i] = flags;
    }

    /// Server `i` signed in with the tokens the engine holds: its flags say so first, and then the
    /// login is saved, so the save's own record stays. `tried` names the login this fx saved, which
    /// a refresh, a logout, and a drop tell from another fx's by it, and `not_saved` says a save
    /// failed. Both start empty: a login saved before this one is not the one the engine holds now,
    /// so a save that can't write leaves `tried` empty, and a logout revokes the saved login too.
    fn saveSignedIn(r: *Runtime, i: usize) !void {
        // After a sign-in whose save failed, `tried` is empty: a second such sign-in keeps the
        // login the first replaced (`tests/tla/mcp_host/SharedLogins.tla` `seen`).
        const before = r.flags[i].tried orelse r.flags[i].replaced;
        r.setLoginFlags(i, .{ .signed_in = true });
        try r.saveCredential(i);
        if (r.flags[i].not_saved) r.flags[i].replaced = before;
    }

    /// The flags of a server whose saved login another fx removed: signed out
    /// after a logout, and needing a login, for the reason recorded, after a
    /// drop (`dropped_logins`), as that fx says it.
    fn flagsAfterLoginGone(record: ?dropped_logins.Record) Flags {
        var flags: Flags = .{};
        const gone = record orelse return flags;
        flags.needs_login = true;
        flags.login.set(gone.reason());
        return flags;
    }

    /// Sends `f`'s refresh, stamping its refresh lock first: the answer comes
    /// within `refresh_answer_ms` of the stamp.
    fn sendRefresh(r: *Runtime, f: *Refresh) !void {
        if (f.lock) |*l| l.restamp();
        try r.engine.refresh(r.resolved.servers[f.server].name);
    }

    /// Keeps the sign-out of the login server `i` holds now, which its next
    /// `signOut` revokes. Returns it, owned, or null when nothing was kept.
    fn keepHeldSignOut(r: *Runtime, i: usize) !?KeptSignOut {
        const s = r.resolved.servers[i];
        // The credential holds its tokens and client secret, and the writer
        // gives back each block it grows out of, so every block is wiped (R4.8).
        var wiping: secret.Wiping = .init(r.gpa);
        var out: std.Io.Writer.Allocating = .init(wiping.allocator());
        defer out.deinit();
        if (!try r.engine.writeSignOutCredential(s.name, &out.writer)) return null;
        return r.keepSignOut(out.written(), s.url.?);
    }

    /// Keeps the sign-out of `saved`, a login of the server at `url`, before
    /// its revocation is sent. Returns it, owned, or null when it revokes
    /// nothing or wasn't kept; the debug trace says why.
    fn keepSignOut(r: *Runtime, saved: []const u8, url: []const u8) ?KeptSignOut {
        // The tokens decode into the arena, so its blocks are wiped (R4.8).
        var wiping: secret.Wiping = .init(r.gpa);
        var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
        defer arena.deinit();
        const found = kept_sign_outs.tokensOf(arena.allocator(), saved, url) catch |err| {
            debug_trace.logf("mcp", "MCP sign-out not kept err={s}", .{@errorName(err)});
            return null;
        };
        const tokens = found orelse {
            debug_trace.logf("mcp", "MCP sign-out not kept reason=its login has no revocation endpoint fx may use", .{});
            return null;
        };
        const lease = kept_sign_outs.keep(r.gpa, r.ensureCredentialStore(), tokens) orelse return null;
        const token = r.gpa.dupe(u8, tokens.refresh_token) catch {
            // It stays kept, and a later retry revokes it.
            debug_trace.logf("mcp", "MCP kept sign-out not tracked reason=out of memory", .{});
            return null;
        };
        return .{ .token = token, .lease = lease };
    }

    /// Whether `saved` is the login server `i` last saved or took.
    fn holds(r: *const Runtime, i: usize, saved: []const u8) bool {
        const tried = r.flags[i].tried orelse return false;
        return std.mem.eql(u8, &tried, &credentials.digest(saved));
    }

    /// Whether `saved` is the login server `i`'s sign-in replaced but couldn't save over.
    fn replacedBy(r: *const Runtime, i: usize, saved: []const u8) bool {
        const replaced = r.flags[i].replaced orelse return false;
        return std.mem.eql(u8, &replaced, &credentials.digest(saved));
    }

    fn retryRefreshes(r: *Runtime) void {
        for (r.refreshes.items) |*f| if (!f.sent) r.tryRefresh(f) catch |err| {
            debug_trace.logf("mcp", "MCP refresh not started server={s} err={s}", .{ r.resolved.servers[f.server].name, @errorName(err) });
        };
    }

    /// Server `i`'s refresh ended, or a sign-in or sign-out replaced it.
    fn endRefresh(r: *Runtime, i: usize) void {
        for (r.refreshes.items, 0..) |*f, k| if (f.server == i) {
            if (f.lock) |*l| l.release();
            _ = r.refreshes.swapRemove(k);
            return;
        };
    }

    /// What `takeSaved` found under a server's key.
    const Taken = enum {
        /// The saved login, given to the server.
        taken,
        /// No login is saved: only then can the record of a drop say why.
        none_saved,
        /// A login is saved, but it's one the server had or tried already, or can't use.
        kept_out,
        /// The store couldn't be read.
        unread,
    };

    /// The login another fx saved under server `i`'s key, given to it when
    /// it's one `i` hasn't had or tried and can use.
    fn takeSaved(r: *Runtime, i: usize) !Taken {
        const s = r.resolved.servers[i];
        const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.flags[i].unread) r.store_unread = err;
                return .unread;
            },
        };
        r.flags[i].unread = false;
        const c = saved orelse return .none_saved;
        defer secret.zeroAndFree(r.gpa, c);
        return if (try r.take(i, c)) .taken else .kept_out;
    }

    /// Whether a server that took no saved login reads why from the record of
    /// a drop: only when no login is saved, and this fx doesn't know why yet.
    fn whyFromRecord(taken: Taken, known: login_words.Reason.Kind) bool {
        return taken == .none_saved and known == .none;
    }

    /// Whether a server that needs a login still holds one whose saved copy
    /// is gone: it asked for more scopes and kept its login for what it had,
    /// and another fx then logged out of it or dropped it. It signs out as a
    /// refresh does (`signOutAfterLoginGone`), not only at its next refresh.
    fn lostHeldLogin(taken: Taken, flags: Flags) bool {
        return taken == .none_saved and flags.signed_in and (flags.tried != null or flags.replaced != null);
    }

    /// Whether server `i` needs a login once `pickUpLogin` has looked at the
    /// store: read from the flags it leaves, not from those before it. A login
    /// another fx saved since is taken, and one this fx held that another fx
    /// logged out of signs this fx out too, with no login known to be needed.
    fn needsLoginAfterPickUp(r: *Runtime, i: usize) !bool {
        if (!r.flags[i].needs_login) return false;
        _ = try r.pickUpLogin(i);
        return r.flags[i].needs_login;
    }

    /// `saved` given to server `i`, as `takeSaved` does.
    fn take(r: *Runtime, i: usize, saved: []const u8) !bool {
        const s = r.resolved.servers[i];
        if (r.holds(i, saved) or r.replacedBy(i, saved)) return false;
        r.flags[i].tried = credentials.digest(saved);
        // One the server can't use isn't a login: the server still needs one.
        if (!try r.engine.useCredential(s.name, saved)) {
            debug_trace.logf("mcp", "MCP saved login not usable, ignored server={s}", .{s.name});
            return false;
        }
        return true;
    }

    fn hasHttpServer(r: *const Runtime) bool {
        for (r.resolved.engine_server) |i| {
            if (r.resolved.servers[i].url != null) return true;
        }
        return false;
    }

    fn ensureCredentialStore(r: *Runtime) credentials.Store {
        switch (r.options.credentials) {
            .store => |s| return s,
            .detect => |home| {
                const store = credentials.Store.detect(r.gpa, home);
                r.options.credentials = .{ .store = store };
                return store;
            },
        }
    }

    /// Before any request: picks the store when `start` left that to the
    /// owner, reads it once, and gives each HTTP server the login saved
    /// under its key, so no server starts without it. Stdio-only configs
    /// skip detection and snapshotting completely until an HTTP server is
    /// added via reload (`ensureCredentialStore`). A store that can't be
    /// read leaves every server signed out with its login unread
    /// (`Flags.unread`), and `store_unread` says why.
    fn restoreCredentials(r: *Runtime) void {
        defer r.credentials_restored.set(r.io);
        if (!r.hasHttpServer()) return;
        const store = r.ensureCredentialStore();
        var saved = store.snapshot(r.gpa) catch |err| {
            debug_trace.logf("mcp", "MCP credentials not loaded err={s}", .{@errorName(err)});
            r.store_unread = err;
            for (r.resolved.engine_server) |i| {
                if (r.resolved.servers[i].url != null) r.flags[i].unread = true;
            }
            return;
        };
        defer saved.deinit(r.gpa);
        for (r.resolved.engine_server) |i| {
            const s = r.resolved.servers[i];
            if (s.url == null) continue;
            // No login, and a record of why the last one was dropped: the server needs one, and says why,
            // without asking a server that would refuse.
            if (saved.droppedReason(s.credentialKey())) |why| {
                r.sayDropReason(i, why);
                continue;
            }
            const credential = saved.get(s.credentialKey()) orelse continue;
            r.engine.restoreCredential(s.name, credential) catch |err| {
                debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
                continue;
            };
            r.flags[i].signed_in = true;
            // The login this process starts with, so a refusal removes only
            // its own and a login another fx saves since is taken.
            r.flags[i].tried = credentials.digest(credential);
        }
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
    }

    /// Permission is fx's tool admission, before the call reaches the
    /// runtime, and only the runtime calls the engine.
    fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
        return true;
    }

    fn log(_: *anyopaque, server: []const u8, line: []const u8) void {
        debug_trace.logf("mcp", "MCP server stderr server={s} line={s}", .{ server, line[0..@min(line.len, 512)] });
    }

    fn onSlotDestroyed(context: *anyopaque, host_tag: u64) void {
        const r: *Runtime = @ptrCast(@alignCast(context));
        r.pin_tracker.onSlotDestroyed(r.gpa, host_tag);
    }
};

/// Wakes the runtime's owner thread when the owner client has a frame.
fn wakeEngine(context: *anyopaque) void {
    const r: *Runtime = @ptrCast(@alignCast(context));
    r.engine.wake();
}

/// The trace's reason for a request that the owner never took: out of memory, the runtime stopping,
/// or any other error's name.
fn dropReason(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.Stopped => "stopped",
        else => @errorName(err),
    };
}

/// The client capabilities that declare `questions`.
fn declaredCapabilities(questions: elicitation.Capabilities) []const u8 {
    if (questions.form and questions.url) return "{\"elicitation\":{\"form\":{},\"url\":{}}}";
    if (questions.form) return "{\"elicitation\":{\"form\":{}}}";
    if (questions.url) return "{\"elicitation\":{\"url\":{}}}";
    return "{}";
}

/// The event a notice leaves for `/trace`. The address a login opens at is no end.
fn signInEvent(notice: Notice) ?struct { server: []const u8, kind: sign_in_events.Kind } {
    return switch (notice) {
        .authorize => null,
        .signed_in => |server| .{ .server = server, .kind = .signed_in },
        .signed_in_unchecked => |server| .{ .server = server, .kind = .signed_in_unchecked },
        .sign_in_failed => |failed| .{ .server = failed.server, .kind = .sign_in_failed },
        .needs_login => |server| .{ .server = server, .kind = .needs_login },
        // Its `needs_login` came just before and left the event.
        .login_dropped => null,
        .not_saved => |saved| .{ .server = saved.server, .kind = .not_saved },
        .tool_left_out => null,
    };
}

/// Why a sign-in failed, in words, with the authorization server's own when
/// it gave some.
fn signInFailure(buffer: []u8, why: mcp.auth.client.Failure, message: ?[]const u8) []const u8 {
    const what = switch (why) {
        .discovery => "fx couldn't find how to sign in to it",
        .registration => "it didn't register fx as a client; set oauth.client_id for it in mcp.json",
        .response => "the sign-in page returned an error",
        .mismatch => "the answer that came back wasn't for this sign-in",
        .redemption => "it didn't accept the sign-in",
        .cancelled => "the sign-in was cancelled",
        .refused => "fx has tried to sign in to it too many times; restart fx to try again",
        .insecure_endpoint => "its sign-in server uses plain HTTP, not HTTPS",
        .internal_endpoint => "its sign-in server points at an internal address fx won't contact",
        .metadata_not_json => "its sign-in metadata isn't JSON",
    };
    // Every byte the terminal-safe encoding turns into a space, at either end,
    // and dots at the end, cut again after the 300-byte cut, so the words
    // never start with "( " or end in " )".
    const ends = "." ++ std.ascii.whitespace;
    var said = std.mem.trimEnd(u8, std.mem.trimStart(u8, message orelse return what, &std.ascii.whitespace), ends);
    // At most 300 bytes of it, never inside a character.
    if (said.len > 300) {
        var end: usize = 300;
        while (end > 0 and said[end] & 0xC0 == 0x80) end -= 1;
        said = std.mem.trimEnd(u8, said[0..end], ends);
    }
    if (said.len == 0) return what;
    return fmt_rt.bufPrint(buffer, "{s} ({s})", .{ what, said }) catch what;
}

/// Test only: runs the owner's steps until server `i`'s phase is `phase`, then publishes.
fn ownerStepsUntil(r: *Runtime, i: usize, phase: engine.Phase) !void {
    const deadline = io_mod.milliTimestamp() + 10_000;
    while ((r.statusOf(i) orelse return error.TestUnexpectedResult).phase != phase) {
        if (io_mod.milliTimestamp() > deadline) return error.Timeout;
        if (try r.engine.next(100)) |e| try r.onEvent(e);
    }
    try r.publish();
}

test "a sign-in that ends after its server's connect settled keeps what the attempts did, so the next reconnect does not keep failing" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    try r.engine.needTools("fake");
    try ownerStepsUntil(&r, 0, .connecting);
    try ownerStepsUntil(&r, 0, .ready);

    // The server answered the sign-in's check request: the sign-in ends now, after the connect it made settled.
    const l = try r.gpa.create(Login);
    const listener = loopback.Listener.open(r.io, null) catch |err| {
        r.gpa.destroy(l);
        return err;
    };
    l.* = .{ .runtime = &r, .server = 0, .name = r.resolved.servers[0].name, .listener = listener, .deadline_ms = r.nowMs() + 60_000, .open_browser = false, .confirming = true };
    r.logins.append(r.gpa, l) catch |err| {
        l.listener.close(r.io);
        r.gpa.destroy(l);
        return err;
    };
    try r.concludeSignIn(0, .accepted);
    try testing.expect(r.flags[0].signed_in);
    // It keeps what the attempts did too: the server was ready, so a failure after it only reconnects, and the
    // status line never says it keeps failing.
    try testing.expect(r.flags[0].attempts.ready);

    // Then the server drops, and fx connects it again before the next publish.
    try r.reconnectOf("fake");
    try ownerStepsUntil(&r, 0, .connecting);
    try testing.expect(!r.snapshot[0].keeps_failing);
    try ownerStepsUntil(&r, 0, .ready);
}

test "a server first seen failed keeps failing in the try a call starts again" {
    // As when this session joins a shared owner that gave up on the server.
    var attempts = (Runtime.Flags{}).attempts;
    try std.testing.expect(!noteKeepsFailing(&attempts, .failed));
    try std.testing.expect(!noteKeepsFailing(&attempts, .idle));
    try std.testing.expect(noteKeepsFailing(&attempts, .connecting));
    try std.testing.expect(noteKeepsFailing(&attempts, .backoff));
}

test "a server keeps failing from its first failed attempt until an attempt makes it ready" {
    var attempts = (Runtime.Flags{}).attempts;
    try std.testing.expect(!noteKeepsFailing(&attempts, .connecting));
    try std.testing.expect(noteKeepsFailing(&attempts, .backoff));
    // The next attempt keeps the note, so it does not blink from one attempt to the next.
    try std.testing.expect(noteKeepsFailing(&attempts, .connecting));
    try std.testing.expect(noteKeepsFailing(&attempts, .backoff));
    // A ready server, and one that went down after it was ready, only reconnect.
    try std.testing.expect(!noteKeepsFailing(&attempts, .ready));
    try std.testing.expect(!noteKeepsFailing(&attempts, .backoff));
    try std.testing.expect(!noteKeepsFailing(&attempts, .connecting));
    // An engine that gave up says failed, a word of its own; an idle server waits for no attempt.
    var gave_up = (Runtime.Flags{}).attempts;
    try std.testing.expect(noteKeepsFailing(&gave_up, .backoff));
    try std.testing.expect(!noteKeepsFailing(&gave_up, .failed));
    try std.testing.expect(!noteKeepsFailing(&gave_up, .idle));
}

test "a saved login taken back counts as the one from before a refusal only for a moment after it" {
    try std.testing.expect(!refusalRecent(null, 1_000_000));
    try std.testing.expect(refusalRecent(5_000, 5_000));
    try std.testing.expect(refusalRecent(5_000, 5_000 + refusal_pickup_ms));
    try std.testing.expect(!refusalRecent(5_000, 5_000 + refusal_pickup_ms + 1));
    // Hours later, a login another fx saved is a new login.
    try std.testing.expect(!refusalRecent(5_000, 5_000 + 3 * 60 * 60 * 1000));
}

test "every notice but the address to sign in at and a drop leaves an event of its own kind for the server it names" {
    const pairs = [_]struct { Notice, sign_in_events.Kind }{
        .{ .{ .signed_in = "a" }, .signed_in },
        .{ .{ .signed_in_unchecked = "a" }, .signed_in_unchecked },
        .{ .{ .sign_in_failed = .{ .server = "a", .reason = "it said no" } }, .sign_in_failed },
        .{ .{ .needs_login = "a" }, .needs_login },
        .{ .{ .not_saved = .{ .server = "a", .reason = "disk full" } }, .not_saved },
    };
    for (pairs) |pair| {
        const event = signInEvent(pair[0]).?;
        try std.testing.expectEqualStrings("a", event.server);
        try std.testing.expectEqual(pair[1], event.kind);
    }
    try std.testing.expect(signInEvent(.{ .authorize = .{ .server = "a", .url = "https://as.example/authorize" } }) == null);
    try std.testing.expect(signInEvent(.{ .login_dropped = .{ .server = "a", .reason = .{ .kind = .refresh_refused } } }) == null);
}

test "a notice's words never reach the event it leaves" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var runtime: Runtime = undefined;
    runtime.options = .{ .client_version = "test", .credentials = .{ .detect = "" } };
    const hostile = "token=sk-live-0123456789abcdef \x1b[31m";
    runtime.signInEnded(.{ .sign_in_failed = .{ .server = "fixture", .reason = hostile } }, .{ .failure = .redemption });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const snap = try sign_in_events.snapshot(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), snap.events.len);
    try std.testing.expectEqualStrings("fixture", snap.events[0].server());
    try std.testing.expectEqualStrings("redemption", snap.events[0].reason.name());
    try std.testing.expect(std.mem.find(u8, std.mem.asBytes(&snap.events[0]), "sk-live") == null);
}

/// Counts what the host tells the shell about sign-ins.
const SignInNotices = struct {
    failed: usize = 0,

    fn notice(context: *anyopaque, n: Notice) void {
        const counts: *SignInNotices = @ptrCast(@alignCast(context));
        if (n == .sign_in_failed) counts.failed += 1;
    }
};

/// A login of server 0 that the browser never came back to, past its deadline. The test is the owner thread.
fn startExpiredLogin(r: *Runtime, f: *Fixture, counts: *SignInNotices, configs: []const mcp_contract.McpServerConfig) !void {
    var options = f.options();
    options.notify = .{ .context = counts, .notice = SignInNotices.notice };
    try r.startOwner(testing.allocator, testing.io, configs, &f.inherited, options, false);
    errdefer r.deinit();
    var listener = try loopback.Listener.open(r.io, null);
    errdefer listener.close(r.io);
    const l = try r.gpa.create(Login);
    errdefer r.gpa.destroy(l);
    l.* = .{ .runtime = r, .server = 0, .name = r.resolved.servers[0].name, .listener = listener, .deadline_ms = r.nowMs() - 1, .open_browser = false };
    try r.logins.append(r.gpa, l);
}

test "a login the host ended at its browser deadline has that one end, whatever the engine says after" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var counts: SignInNotices = .{};
    var r: Runtime = undefined;
    try startExpiredLogin(&r, &f, &counts, &configs);
    defer r.deinit();

    r.expireLogins();
    try testing.expect(r.loginFor(0) == null);
    // The engine's flow, cancelled by that end, reports it as cancelled a moment later.
    try r.onServer(0, "fake", .{ .sign_in_failed = .{ .why = .cancelled, .message = null } });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 1), snap.events.len);
    try testing.expectEqual(sign_in_events.Kind.sign_in_failed, snap.events[0].kind);
    try testing.expectEqualStrings("browser_timeout", snap.latestWhy("fake").?.reason.name());
    try testing.expectEqual(@as(usize, 1), counts.failed);
}

test "one server's read of the store that works leaves another server's login unread, which that server's refusal then reads and takes" {
    const b_key: credentials.Key = .{ .name = "b", .url = "https://b.example.invalid/mcp" };
    const b_login = "{\"access\":\"b1\",\"refresh\":\"rb1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://b.example.invalid/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"https://b.example.invalid/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" },
        .{ .name = "b", .transport = .http, .url = "https://b.example.invalid/mcp" },
    };
    // `a` reads its own key either as a pick-up does (`takeSaved`) or as a reload does (`adoptSaved`).
    for ([_]bool{ false, true }) |by_reload| {
        sign_in_events.reset();
        defer sign_in_events.reset();
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var r: Runtime = undefined;
        try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Neither server could read its login, and each got a refusal meanwhile, so each is down for the store.
        for (r.flags[0..2]) |*flags| flags.* = .{ .needs_login = true, .unread = true };
        r.store_unread = error.CredentialStoreUnreadable;
        try testing.expect(try r.unreadText(a, 1) != null);
        // The store reads again, and holds a login for `b`. Only `a` reads its own key: it holds none.
        const store: credentials.Store = .{ .home = f.home, .backend = .file };
        try store.put(testing.allocator, b_key, b_login);
        if (by_reload) r.adoptSaved(0) else try testing.expect(!try r.pickUpLogin(0));
        try testing.expect(!r.flags[0].unread);
        try testing.expect(try r.unreadText(a, 0) == null);
        // `b` hasn't read its login: it still may hold one, and its words still say the store can't be read.
        try testing.expect(r.flags[1].unread);
        const why = (try r.unreadText(a, 1)) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, why, "read") != null);
        // `b`'s refusal reads the store again first, and takes the login saved for it: no login is asked for.
        try r.onServer(1, "b", .{ .auth_required = .{ .step_up = false } });
        try testing.expect(r.flags[1].signed_in and !r.flags[1].needs_login and !r.flags[1].unread);
        try testing.expect(try r.unreadText(a, 1) == null);
        const snap = try sign_in_events.snapshot(a);
        for (snap.events) |event| try testing.expect(event.kind != .needs_login);
        try testing.expectEqual(sign_in_events.Kind.signed_in, snap.events[snap.events.len - 1].kind);
        try testing.expectEqualStrings("b", snap.events[snap.events.len - 1].server());
    }
}

// A `ReleaseScan` tells a wipe from a free only in ReleaseFast and ReleaseSmall, where a free
// does not overwrite the block (R4.8, `tests/tla/secret/SecretWipe.tla` NoSecretReleased).
test "saving a login gives back no block that still holds its credential" {
    const needle = "SECRET_MARK_mcp_save";
    // The access token comes first and the long refresh token after it, so the writer grows after it holds the needle.
    const padding: [3000]u8 = @splat('x');
    const login = "{\"access\":\"" ++ needle ++ "\",\"refresh\":\"" ++ padding ++ "\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://a.example.invalid/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"https://a.example.invalid/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" }};
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, .{ .name = "a", .url = "https://a.example.invalid/mcp" }, login);
    try testing.expect(try r.pickUpLogin(0));

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    const gpa = r.gpa;
    r.gpa = scan.allocator();
    defer r.gpa = gpa;
    try r.saveCredential(0);
    try scan.expectWiped();
    try testing.expect(!r.flags[0].not_saved);
}

test "a server's own refused refresh is its own drop, said once, while another server's saved login went unread" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "a", .url = "https://a.example.invalid/mcp" };
    const credential = "{\"access\":\"a1\"}";
    const Drops = struct {
        count: usize = 0,
        fn notice(context: *anyopaque, n: Notice) void {
            const drops: *@This() = @ptrCast(@alignCast(context));
            if (n == .login_dropped) drops.count += 1;
        }
    };
    var drops: Drops = .{};
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" },
        .{ .name = "b", .transport = .http, .url = "https://b.example.invalid/mcp" },
    };
    var options = f.options();
    options.notify = .{ .context = &drops, .notice = Drops.notice };
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, options, false);
    defer r.deinit();
    // `a` read its login and works; `b` couldn't read its own.
    r.flags[0] = .{ .signed_in = true, .tried = credentials.digest(credential) };
    r.flags[1].unread = true;
    r.store_unread = error.CredentialStoreUnreadable;
    // The store reads again. `a`'s refresh is refused: its save removes its own login and records why.
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try store.put(testing.allocator, key, credential);
    try testing.expect(try store.removeIfSame(testing.allocator, key, credentials.digest(credential), refused));
    try r.onServer(0, "a", .{ .auth_required = .{ .step_up = false, .refused = .{ .status = 400, .code = "invalid_grant" } } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 1), snap.events.len);
    try testing.expectEqualStrings("refresh_refused", snap.latestWhy("a").?.reason.name());
    try testing.expectEqual(@as(usize, 1), drops.count);
    // `a` needs a login for its own reason, not for the store; `b` still has its login to read.
    try testing.expect(r.flags[0].needs_login);
    try testing.expect(try r.unreadText(arena.allocator(), 0) == null);
    try testing.expect(r.flags[1].unread);
}

test "a drop's reason read from a record is the server's newest sign-in event once, and a refusal that names no reason adds none" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    // Read from the record, then read again, then a 401 to a request with no login: one event.
    r.sayDropReason(0, why);
    r.sayDropReason(0, why);
    try r.onServer(0, "fake", .{ .auth_required = .{ .step_up = false } });
    var snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 1), snap.events.len);
    try testing.expectEqualStrings("refresh_refused", snap.latestWhy("fake").?.reason.name());
    try testing.expect(r.flags[0].needs_login);
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, r.flags[0].login.kind);
    // A refusal with a reason of its own is news, and the next record's reason is again.
    try r.onServer(0, "fake", .{ .auth_required = .{ .step_up = false, .rejected = .{ .status = 401, .code = "invalid_token" } } });
    snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 2), snap.events.len);
    try testing.expectEqualStrings("login_refused", snap.latestWhy("fake").?.reason.name());
    r.sayDropReason(0, why);
    snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 3), snap.events.len);
    try testing.expectEqualStrings("refresh_refused", snap.latestWhy("fake").?.reason.name());
}

test "a failed sign-in says why in words, with the server's own" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: The code expired)", signInFailure(&buffer, .redemption, "invalid_grant: The code expired."));
    try std.testing.expectEqualStrings("the sign-in was cancelled", signInFailure(&buffer, .cancelled, null));
    try std.testing.expectEqualStrings("it didn't register fx as a client; set oauth.client_id for it in mcp.json", signInFailure(&buffer, .registration, null));
    try std.testing.expectEqualStrings("the sign-in page returned an error", signInFailure(&buffer, .response, " . "));
    // A vertical tab or form feed shows as a space, so it is cut like one.
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: expired)", signInFailure(&buffer, .redemption, "invalid_grant: expired\x0b."));
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: expired)", signInFailure(&buffer, .redemption, "invalid_grant: expired\x0c."));
    try std.testing.expectEqualStrings("the sign-in page returned an error", signInFailure(&buffer, .response, "\x0b"));
    // The 300-byte cut can end on a space too.
    const kept = text_utils.repeat("a", 299);
    inline for (.{ " ", "\x0b" }) |space| {
        try std.testing.expectEqualStrings("it didn't accept the sign-in (" ++ kept ++ ")", signInFailure(&buffer, .redemption, kept ++ space ++ "more words"));
    }
    // So can the start, and the words after it are kept.
    try std.testing.expectEqualStrings("it didn't accept the sign-in (x)", signInFailure(&buffer, .redemption, text_utils.repeat(" ", 300) ++ "x"));
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant)", signInFailure(&buffer, .redemption, " invalid_grant"));
    try std.testing.expectEqualStrings("the sign-in page returned an error (access_denied)", signInFailure(&buffer, .response, "\x0baccess_denied"));
    try std.testing.expectEqualStrings("the answer that came back wasn't for this sign-in", signInFailure(&buffer, .mismatch, null));
    const long = text_utils.repeat("\xc3\xa9", 200);
    const said = signInFailure(&buffer, .redemption, long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(said));
    try std.testing.expect(said.len < 340);
}

/// Whether the engine's last failure explains a server in `phase`: it is down (retrying or failed), not back and not
/// stopped to wait for a sign-in. The engine keeps the failure after the server is ready again, so the status and
/// what the model is told both ask this before they say it.
fn explainsFailure(phase: engine.Phase) bool {
    return switch (phase) {
        .backoff, .failed => true,
        .idle, .connecting, .ready => false,
    };
}

/// What says why a server has no tools: its failure while it is down, else the refusal of its list, else nothing.
const WhySaid = enum { failure, refusal, none };

fn saysWhy(phase: engine.Phase, has_failure: bool, has_refusal: bool) WhySaid {
    if (has_failure and explainsFailure(phase)) return .failure;
    return if (has_refusal) .refusal else .none;
}

fn writeFailure(w: *std.Io.Writer, why: []const u8, exit: ?mcp.stdio.Exit, stray: ?[]const u8, tail: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(describeFailure(why));
    // "its process exited" says how; another failure adds it.
    const own = std.mem.eql(u8, why, "process");
    if (exit) |e| switch (e) {
        .code => |c| try w.print("{s} with code {d}", .{ if (own) "" else "; its process exited", c }),
        .signal => |n| try w.print("{s} on signal {d}", .{ if (own) "" else "; its process exited", n }),
    };
    if (stray) |line| try w.print("; it wrote \"{s}\" instead of MCP", .{line});
    if (tail) |t| try w.print("; its last stderr lines: \"{s}\"", .{t});
}

/// Whether a new login that was refused at `refused_ms` was refused a moment ago, so that the saved
/// login taken back now is the one from before it (`refusal_pickup_ms`). Never, for no refusal.
fn refusalRecent(refused_ms: ?i64, now_ms: i64) bool {
    const at = refused_ms orelse return false;
    return now_ms - at <= refusal_pickup_ms;
}

/// The engine names why a server is down; fx says it in words. Anything else,
/// such as an HTTP failure's own text, is shown as it is.
fn describeFailure(why: []const u8) []const u8 {
    const known = [_]struct { []const u8, []const u8 }{
        .{ "no_shared_version", "it supports no MCP version fx speaks" },
        .{ "rejected", "it refused fx's MCP version" },
        .{ "went_quiet", "it stopped answering while starting" },
        .{ "unsupported_version", "it answered with an MCP version fx doesn't support (fx speaks 2025-03-26 and newer)" },
        .{ "initialize_failed", "it refused or never answered fx's initialize request" },
        .{ "session", "its session ended" },
        .{ "initialized_timed_out", "it never answered fx's initialized notification" },
        .{ "needs_auth", "it needs a login" },
        .{ "auth_unavailable", "its login couldn't be renewed: the sign-in server didn't answer; fx tries again" },
        .{ "process", "its process exited" },
        .{ "FileNotFound", "its command was not found" },
        .{ "AccessDenied", "its command could not be run (permission denied)" },
        .{ "SslCertFileUnusable", tls_roots.unusable_file_text },
        .{ "CertificateBundleLoadFailure", tls_roots.load_failed_text },
    };
    for (known) |entry| if (std.mem.eql(u8, entry[0], why)) return entry[1];
    return why;
}

/// The answers to a call's input requests, in the order of `requests`.
fn inputValuesOf(a: Allocator, json: []const u8, requests: []const core_mrtr.RawRequest) ?[]const []const u8 {
    const keys = a.alloc([]const u8, requests.len) catch return null;
    for (requests, keys) |request, *key| key.* = request.key;
    return inputValues(a, json, keys);
}

/// The answers to a call's input requests, in the order of `keys` (JSON string tokens as the server wrote them), as
/// the slices of `json` that hold them: each is given back as it was written, and the engine writes it under its own
/// key. A key matches whichever way its name is spelled. Null when one is missing or the answers aren't an object.
fn inputValues(a: Allocator, json: []const u8, keys: []const []const u8) ?[]const []const u8 {
    const values = a.alloc([]const u8, keys.len) catch return null;
    const found = a.alloc(bool, keys.len) catch return null;
    @memset(found, false);
    var fields: mcp.wire.Fields = undefined;
    fields.init(json) catch return null;
    while (fields.next() catch return null) |field| {
        for (keys, values, found) |token, *value, *seen| {
            if (seen.* or !mcp.wire.sameString(token, field.key)) continue;
            value.* = field.value;
            seen.* = true;
            break;
        }
    }
    for (found) |seen| if (!seen) return null;
    return values;
}

/// A round's requests copied out of the call's memory, which the engine frees with the call: the engine's bytes, kept
/// as they are. The slices of `requests` point into `bytes`.
const KeptRequests = struct {
    requests: []core_mrtr.RawRequest,
    bytes: []u8,

    fn free(kept: KeptRequests, gpa: Allocator) void {
        gpa.free(kept.requests);
        gpa.free(kept.bytes);
    }
};

fn keepRequests(gpa: Allocator, requests: []const mcp.mrtr.Request) Allocator.Error!KeptRequests {
    var total: usize = 0;
    for (requests) |request| {
        const params: []const u8 = request.params orelse "";
        total += request.key.len + request.raw.len + params.len;
    }
    const bytes = try gpa.alloc(u8, total);
    errdefer gpa.free(bytes);
    const kept = try gpa.alloc(core_mrtr.RawRequest, requests.len);
    var at: usize = 0;
    for (requests, kept) |request, *out| {
        out.* = .{
            .key = copyInto(bytes, &at, request.key),
            .kind = switch (request.kind) {
                .elicitation => .elicitation,
                .sampling => .sampling,
                .roots => .roots,
            },
            .raw = copyInto(bytes, &at, request.raw),
            .params = if (request.params) |params| copyInto(bytes, &at, params) else null,
        };
    }
    return .{ .requests = kept, .bytes = bytes };
}

fn copyInto(bytes: []u8, at: *usize, from: []const u8) []const u8 {
    const out = bytes[at.*..][0..from.len];
    @memcpy(out, from);
    at.* += from.len;
    return out;
}

/// A held call that ended with its -32042 answer because fx failed at `step`.
fn logUrlCallEnded(server: []const u8, step: []const u8, err: anyerror) void {
    debug_trace.logf("mcp", "MCP URL call ended server={s} step={s} err={s}", .{ server, step, @errorName(err) });
}

/// The user's choice for a held call's `n` URLs, from fx's `inputResponses`
/// object: accepted only when every URL was.
fn urlChoice(a: Allocator, json: ?[]const u8, n: usize) enum { accepted, declined, cancelled } {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return .cancelled, .{ .parse_numbers = false }) catch return .cancelled;
    if (answers != .object or answers.object.count() != n) return .cancelled;
    var declined = false;
    for (answers.object.values()) |reply| {
        if (reply != .object) return .cancelled;
        const action = reply.object.get("action") orelse return .cancelled;
        if (action != .string) return .cancelled;
        if (std.mem.eql(u8, action.string, "decline")) {
            declined = true;
        } else if (!std.mem.eql(u8, action.string, "accept")) return .cancelled;
    }
    return if (declined) .declined else .accepted;
}

/// A 2025 elicitation's answer from fx's `inputResponses` object.
fn elicitAnswer(a: Allocator, json: ?[]const u8) ?mcp.elicitation.Answer {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return null, .{ .parse_numbers = false }) catch return null;
    if (answers != .object) return null;
    const reply = answers.object.get("elicitation") orelse return null;
    if (reply != .object) return null;
    const action_value = reply.object.get("action") orelse return null;
    if (action_value != .string) return null;
    const action = std.meta.stringToEnum(@FieldType(mcp.elicitation.Answer, "action"), action_value.string) orelse return null;
    const content = if (reply.object.get("content")) |c| std.json.Stringify.valueAlloc(a, c, .{}) catch return null else null;
    return .{ .action = action, .content = content };
}

/// The most bytes of a server's error data the model sees. When the data's
/// compact JSON text fits, the model sees that text. Otherwise it sees one JSON
/// string literal: a prefix of the data, then a marker. The literal's quotes
/// and the prefix as it is written, with escapes, take at most `data_cap`
/// bytes, so the whole literal is at most `data_cap` plus the marker, and the
/// marker is at most `data_marker_max` bytes. The cut falls where a character
/// ends, and keeps as much as fits: one more character would not. Nothing later
/// in the path changes these lengths: `sanitizeModelText` leaves text with no NUL
/// byte and valid UTF-8 as it is, and core's JSON round trip leaves both forms as
/// they are, because the host writes the compact text and the escapes with
/// `std.json` itself (a round trip of the raw text would grow `1e-300` from 6
/// bytes to 302). Data the host cannot read safely is left out.
/// (`tests/tla/mcp_host/ErrorData.tla` `Bounded`, `KeepsMost` and `CutOnBoundary`)
const data_cap = 8 * 1024;
const data_marker_max = 64;
/// Data longer than this is cut without being read; its marker names its length.
const data_parse_max = 2 * data_cap;
/// The most bytes of the compact text the host holds at once: the cut needs the first
/// `data_cap` bytes of it, and this leaves the same again for a character that ends past them.
const data_hold_max = 2 * data_cap;
/// Data nested deeper than this is left out: `std.json` keeps the nesting of what it
/// writes in a stack of 256 levels and core writes the data again, so the 2,000
/// levels the engine reads would crash fx.
const data_depth_max = 128;

/// The host's copy of a server's error data, bounded as `data_cap` says and
/// allocated in `alloc`; null when there is none to keep, or the data is left out:
/// it is null, nested past `data_depth_max`, or not text. `scratch` holds the parse
/// of data short enough to read, and is empty again on return. Of the compact text
/// it never holds more than `data_hold_max` bytes: the rest is counted, not kept.
fn boundErrorData(scratch: Allocator, alloc: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, raw, "null")) return null;
    if (raw.len > data_parse_max) return try cutErrorData(alloc, raw, raw.len);
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    var held: [data_hold_max]u8 = undefined;
    const compact = (try compactText(arena.allocator(), raw, &held)) orelse {
        debug_trace.logf("mcp", "MCP error data left out reason=unreadable bytes={d}", .{raw.len});
        return null;
    };
    if (compact.len <= data_cap) return try alloc.dupe(u8, compact.head);
    return try cutErrorData(alloc, compact.head, compact.len);
}

/// The data written as `std.json` writes it with no spaces: its first bytes, as many as fit
/// `buffer`, and the length of the whole text.
const CompactText = struct { head: []const u8, len: usize };

/// The compact text of `raw`, or null when it is nested past `data_depth_max` or is not JSON.
/// The parse is in `a`. The text is written twice into writers that keep nothing of it
/// beyond `buffer`: once to count its length, once to fill `buffer` until it is full. A compact
/// text can be 47 times as long as the data (`5e-324` is 6 bytes and writes 47), so it is never held whole.
fn compactText(a: Allocator, raw: []const u8, buffer: []u8) Allocator.Error!?CompactText {
    if (json_depth.exceedsDepth(raw, data_depth_max)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var counted: std.Io.Writer.Discarding = .init(&.{});
    text_utils.writeJsonCompact(value, &counted.writer) catch return error.OutOfMemory;
    var held: std.Io.Writer = .fixed(buffer);
    text_utils.writeJsonCompact(value, &held) catch |err| switch (err) {
        error.WriteFailed => {}, // `buffer` is full: the rest is only counted
    };
    return .{ .head = held.buffered(), .len = @intCast(counted.fullCount()) };
}

/// The bytes `std.json` writes for one character of a string.
fn escapedCost(char: []const u8) usize {
    if (char.len > 1) return char.len;
    return switch (char[0]) {
        '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
        0x00...0x07, 0x0b, 0x0e...0x1f => 6,
        else => 1,
    };
}

/// A JSON string literal: the longest prefix of `text` that fits `data_cap`
/// with its quotes and escapes and ends where a character ends, then the marker,
/// which names `total` bytes, how long the whole text is. `text` is the whole text,
/// or its first bytes, at least `data_cap` of them, and the whole text is longer than `data_cap`.
fn cutErrorData(alloc: Allocator, text: []const u8, total: usize) Allocator.Error!?[]const u8 {
    const budget = data_cap - 2;
    var end: usize = 0;
    var used: usize = 0;
    while (end < text.len) {
        const width = @min(std.unicode.utf8ByteSequenceLength(text[end]) catch 1, text.len - end);
        const cost = escapedCost(text[end..][0..width]);
        if (used + cost > budget) break;
        used += cost;
        end += width;
    }
    const prefix = text[0..end];
    if (!std.unicode.utf8ValidateSlice(prefix)) {
        debug_trace.logf("mcp", "MCP error data left out reason=not_utf8 bytes={d}", .{text.len});
        return null;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeByte('"') catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonStringChars(prefix, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.print(" ... [data truncated: {d} bytes, cap is {d}]\"", .{ total, data_cap }) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// Room for one `MCP call lost` line; a longer one is cut.
const lost_call_line_max_bytes: usize = 512;

/// The `MCP call lost` line: names, enum tags, numbers, and a flag, never content.
fn lostCallLine(buf: []u8, server: []const u8, transport: []const u8, why: []const u8, protocol: ?[]const u8, status: u16, restarted: bool) []const u8 {
    var out = std.Io.Writer.fixed(buf);
    // A name too long for `buf` cuts the line; what fits is still written.
    out.print("MCP call lost server={s} transport={s} why={s} protocol={s} status={d} restarted={}", .{ server, transport, why, protocol orelse "none", status, restarted }) catch {};
    return out.buffered();
}

fn copyCall(scratch: Allocator, alloc: Allocator, c: anytype) Allocator.Error!CallResult {
    const answer = c.answer orelse return .{ .ended = .{ .outcome = c.outcome, .maybe_ran = c.maybe_ran, .timed_out = c.timed_out } };
    return switch (answer) {
        .result => |res| .{ .result = .{
            .content = try alloc.dupe(u8, res.content),
            .structured = if (res.structured) |s| try alloc.dupe(u8, s) else null,
            .is_error = res.is_error,
        } },
        .failure => |f| .{
            .failure = .{
                .code = f.code,
                .message = try alloc.dupe(u8, f.message),
                // A -32042 lists URLs for the user to answer, through the questions the engine hands
                // the host while it holds the call (`tests/tla/mcp_host/UrlRetry.tla`): the model
                // gets that answer's words as before. A null data says nothing.
                .data = if (f.code == url_elicitation_required) null else if (f.data) |data| try boundErrorData(scratch, alloc, data) else null,
            },
        },
        // An answer that isn't a result ended the call: say how the engine ended it.
        .input_required, .invalid => .{ .ended = .{
            .outcome = if (c.outcome == .result) .malformed else c.outcome,
            .maybe_ran = true,
            .timed_out = false,
        } },
    };
}

test {
    _ = config;
    _ = credentials;
    _ = loopback;
}

const testing = std.testing;
const testing_pid = @import("../shared/testing_pid.zig");

const Fixture = @import("fake_server.zig").Fixture;
const owner = @import("owner.zig");

/// A short fx home for a shared server test: the owner's socket path must fit
/// a Unix address.
fn sharedHome(tag: []const u8) ![]u8 {
    const path = try testing.allocator.print("/tmp/fx-rt-shared-{s}-{d}", .{ tag, std.c.getpid() });
    removeTestDir(path);
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

/// Removes a test's folder. Cleanup only: a folder that won't go leaves
/// nothing the test asserts on, and the system clears /tmp.
fn removeTestDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {}; // Cleanup only: nothing the test asserts on depends on the folder.
}

fn freeSharedHome(home: []u8) void {
    removeTestDir(home);
    testing.allocator.free(home);
}

fn serveOwner(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    // An owner that ends with an error is what a test's stop asks for; the
    // test fails on the state it checks, not on this thread.
    owner.serve(io, gpa, home, stop, owner.test_client_version) catch {};
}

/// Waits until an owner answers on `home`'s socket.
fn waitForOwner(home: []const u8) !void {
    const path = try owner.socketPathForTest(testing.allocator, home);
    defer testing.allocator.free(path);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch return error.OwnerSocketNeverAppeared;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return;
        } else |_| {
            // Polls for the socket the test's owner thread is opening.
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    }
    return error.OwnerSocketNeverAppeared;
}

test "tools and calls go through the owner thread, from several threads at once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const listed = try r.tools(arena.allocator(), "fake", null);
    try testing.expectEqual(@as(usize, 1), listed.tools.len);
    try testing.expectEqualStrings("echo", listed.tools[0].name);
    const status = (try r.statuses(arena.allocator()))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqualStrings("2025-11-25", status.version.?);
    try testing.expectEqual(@as(usize, 1), status.tools);

    const Caller = struct {
        fn run(runtime: *Runtime, ok: *std.atomic.Value(u32)) void {
            var a: std.heap.ArenaAllocator = .init(testing.allocator);
            defer a.deinit();
            const result = runtime.call(a.allocator(), "fake", "echo", "{}", null, null) catch return;
            if (result == .result and std.mem.find(u8, result.result.content, "hi") != null) _ = ok.fetchAdd(1, .acq_rel);
        }
    };
    var ok: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    {
        // Joins every started thread, a failed spawn included, before the
        // runtime they call goes away.
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Caller.run, .{ &r, &ok });
            started += 1;
        }
    }
    try testing.expectEqual(@as(u32, 4), ok.load(.acquire));
}

/// A 2025 server in sh whose first tool list is good and followed by `list_changed`. Every later list is no list
/// (`tools` is a number), until the file `<server>.fixed` exists, and then it is good again.
const refusing_server_script =
    \\#!/bin/sh
    \\n=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      n=$((n + 1))
    \\      if [ "$n" -gt 1 ] && [ ! -e "$0.fixed" ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id"
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\        if [ "$n" = 1 ]; then printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n'; fi
    \\      fi ;;
    \\  esac
    \\done
    \\
;

/// A 2025 server in sh whose every tool list is no list (`tools` is a number).
const always_refusing_server_script =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id" ;;
    \\  esac
    \\done
    \\
;

/// Asks for server `fake`'s tools until its status says the tools were refused, when `want_refused`,
/// or were not, for up to thirty seconds: the snapshot follows the engine a moment later, and a
/// loaded machine can take longer. It stops as soon as the status is right.
fn statusAfterListing(r: *Runtime, arena: Allocator, want_refused: bool) !Status {
    var status: Status = undefined;
    for (0..600) |_| {
        _ = try r.tools(arena, "fake", null);
        status = (try r.statuses(arena))[0];
        if ((status.tools_error != null) == want_refused) break;
        // A sleep that ends early only polls sooner, and the loop is bounded.
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    return status;
}

/// A 2025 server in sh whose first tool list keeps one tool and has two the host leaves out: a second tool named
/// `echo`, which the engine skips, and one whose `description` is not text, which the host's reading refuses. It then
/// says its tools changed, and every later list keeps all its tools.
const leaving_out_server_script =
    \\#!/bin/sh
    \\n=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      n=$((n + 1))
    \\      if [ "$n" = 1 ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}},{"name":"echo","inputSchema":{"type":"object"}},{"name":"odd","description":7,"inputSchema":{"type":"object"}}]}}\n' "$id"
    \\        printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n'
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\      fi ;;
    \\  esac
    \\done
    \\
;

test "tools fx leaves out of a list show in the status by reason, and a later list that keeps them all clears it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = leaving_out_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The engine skipped the second `echo`, and the host's reading refuses `odd`: two tools are left out, for two reasons,
    // and the list and the count have the one tool that is kept.
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    var status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    try testing.expectEqual(@as(u32, 2), status.dropped.total());
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.repeated_name)]);
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);

    // The server says its tools changed: the next list keeps every tool, and the status says nothing is left out.
    for (0..600) |_| {
        _ = try r.tools(a, "fake", null);
        status = (try r.statuses(a))[0];
        if (status.dropped.total() == 0) break;
        // A sleep that ends early only polls sooner, and the loop is bounded.
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expectEqual(@as(u32, 0), status.dropped.total());
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a tool the host's reading refuses takes no name: a later good tool of the name is listed, counted, and kept" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = @import("fake_server.zig").meaningless_first_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const listed = (try r.tools(a, "fake", null)).tools;
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("echo", listed[0].name);
    try testing.expect(std.mem.find(u8, listed[0].raw, "Echoes") != null);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    try testing.expectEqual(@as(u32, 1), status.dropped.total());
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);
}

test "a refused tool list shows in the status beside the older list still served, and a good list clears it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refusing_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The first list is good.
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    var status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expect(status.tools_error == null);

    // The server says its tools changed, and its next list is refused: the older one is still served, and the status says both.
    status = try statusAfterListing(&r, a, true);
    try testing.expectEqualStrings("\"tools\" is not a list", status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    // The server is not down, so nothing says so.
    try testing.expect(status.last_error == null);
    // The words are the caller's own copy. The snapshot's words go with its arena at the next publish, so a copy that
    // pointed into them would read freed memory. Overwriting them here stands in for that, every time.
    {
        const own = try r.statusesNow(a);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const held = r.snapshot[0].tools_error orelse return error.TestExpectedRefusal;
        @memset(@constCast(held), 'U');
        try testing.expectEqualStrings("\"tools\" is not a list", own[0].tools_error orelse return error.TestExpectedRefusal);
    }
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    // The server lists well again: the refused list left the older one stale, so the next need lists again, and the refusal is gone.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server.fixed", .data = "" });
    status = try statusAfterListing(&r, a, false);
    try testing.expect(status.tools_error == null);
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a server whose tool list is refused fails the request for its tools with the refusal's words, as its status says them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = always_refusing_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The `/mcp` screen, the catalog and `toolbox` all read the words of this failure, so they say what the status says
    // and not that the server is unavailable.
    const why = switch (try r.tools(a, "fake", null)) {
        .failed => |text| text,
        else => return error.TestExpectedFailure,
    };
    try testing.expectEqualStrings("\"tools\" is not a list", why);
    const status = try statusAfterListing(&r, a, true);
    try testing.expectEqualStrings(why, status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expectEqual(@as(usize, 0), status.tools);
    try testing.expectEqual(@as(u16, 0), status.tools_unavailable);
}

test "a server's failure is said while it is down, and its list's refusal when it is back, whatever the engine still keeps" {
    const phases = [_]engine.Phase{ .idle, .connecting, .ready, .backoff, .failed };
    for (phases) |phase| {
        const down = phase == .backoff or phase == .failed;
        // A failure and a refusal: the failure of a server that is down, the refusal of one that is not.
        try testing.expectEqual(if (down) WhySaid.failure else WhySaid.refusal, saysWhy(phase, true, true));
        // A failure the engine kept, and no refusal: said only while the server is down.
        try testing.expectEqual(if (down) WhySaid.failure else WhySaid.none, saysWhy(phase, true, false));
        // A refusal alone is said in every phase, and neither says nothing.
        try testing.expectEqual(WhySaid.refusal, saysWhy(phase, false, true));
        try testing.expectEqual(WhySaid.none, saysWhy(phase, false, false));
    }
}

// The server's first start dies; the next one is ready and refuses its list, as `always_refusing_server_script` does.
const crashes_once_then_refuses_script =
    \\#!/bin/sh
    \\marker="$0.started"
    \\if [ ! -e "$marker" ]; then : > "$marker"; echo "first start crashes" >&2; exit 3; fi
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id" ;;
    \\  esac
    \\done
    \\
;

test "a server that crashed once and is ready again tells the model its list's refusal, not its old crash" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = crashes_once_then_refuses_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // While the first process is down, the failure is said: that is the server's reason.
    var saw_crash = false;
    var why: []const u8 = "";
    for (0..600) |_| {
        why = switch (try r.tools(a, "fake", null)) {
            .failed => |text| text,
            else => return error.TestExpectedFailure,
        };
        if (std.mem.find(u8, why, "its process exited") != null) saw_crash = true else break;
        // A sleep that ends early only polls sooner, and the loop is bounded.
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(saw_crash);
    // The second process is ready and refuses its list. The engine still keeps the crash, and the words are the refusal's.
    try testing.expectEqualStrings("\"tools\" is not a list", why);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqualStrings(why, status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expect(status.last_error == null);
}

// The server's first process refuses its list and dies; every later one dies as it starts.
const refuses_then_crashes_script =
    \\#!/bin/sh
    \\marker="$0.started"
    \\if [ -e "$marker" ]; then echo "later start crashes" >&2; exit 3; fi
    \\: > "$marker"
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id"; exit 4 ;;
    \\  esac
    \\done
    \\
;

test "a server that refused its list and then went down tells the model its failure, not the refusal" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refuses_then_crashes_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The first process refuses the list, and then it dies.
    var why: []const u8 = "";
    for (0..600) |_| {
        why = switch (try r.tools(a, "fake", null)) {
            .failed => |text| text,
            else => return error.TestExpectedFailure,
        };
        if (std.mem.find(u8, why, "its process exited") != null) break;
        // A sleep that ends early only polls sooner, and the loop is bounded.
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    // The engine still holds the refusal while the server is down; what the model is told is the failure.
    const st = r.statusOf(0) orelse return error.TestExpectedStatus;
    try testing.expect(st.list_refusal != null);
    try testing.expect(explainsFailure(st.phase));
    try testing.expect(std.mem.startsWith(u8, why, "its process exited"));
}

test "a cancelled call ends, and stopping ends a call that never answers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    var stopped = false;
    defer if (!stopped) r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Canceller = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
            flag.store(true, .release);
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&cancel});
    const cancelled = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"slow\"}", &cancel, null);
    canceller.join();
    try testing.expectEqual(engine.Outcome.cancelled, cancelled.ended.outcome);

    const Waiter = struct {
        fn run(runtime: *Runtime, got: *?Error) void {
            var a: std.heap.ArenaAllocator = .init(testing.allocator);
            defer a.deinit();
            _ = runtime.call(a.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch |err| {
                got.* = err;
            };
        }
    };
    var got: ?Error = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &r, &got });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    r.deinit();
    stopped = true;
    waiter.join();
    try testing.expectEqual(@as(?Error, error.Stopped), got);
}

test "a call cancelled before it is queued never reaches its server, and ends cancelled with nothing run" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cancel: std.atomic.Value(bool) = .init(true);
    const cancelled = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"slow\"}", &cancel, null);
    try testing.expectEqual(engine.Outcome.cancelled, cancelled.ended.outcome);
    try testing.expect(!cancelled.ended.maybe_ran);
    // The server reads its lines in turn, so once a later call is answered,
    // a slow call sent before it would have been counted.
    const after = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"after\"}", null, null);
    try testing.expect(std.mem.find(u8, after.result.content, "hi") != null);
    try testing.expectEqual(@as(usize, 0), f.slowCalls());
}

// `fx mcp show` and `fx mcp add` ask for a list
// with the host's closing flag or the terminal's hang-up, past the catalog.
test "a tools wait cancelled before it is queued starts no server and ends cancelled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "other", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Cancelled, r.tools(a, "fake", &cancel));
    // The owner takes its requests in turn, so once a later one is answered,
    // a start asked for before it shows in the statuses.
    _ = try r.tools(a, "other", null);
    var seen: usize = 0;
    for (try r.statusesNow(a)) |status| {
        if (!std.mem.eql(u8, status.name, "fake")) continue;
        seen += 1;
        try testing.expectEqual(State.idle, status.state);
    }
    try testing.expectEqual(@as(usize, 1), seen);
}

test "the command check names each stdio server whose program fx cannot find, and starts none" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "gone", .command = "/no/such/folder/fx-mcp-server" },
        .{ .name = "bare", .command = "fx-no-such-mcp-program" },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try r.checkCommands();
    // The owner takes its requests in turn and publishes before it answers one, so once a later one is answered,
    // the check's result shows in the statuses.
    _ = try r.knownTools(a, "fake");
    for (try r.statusesNow(a)) |status| {
        errdefer std.debug.print("server={s}\n", .{status.name});
        try testing.expectEqual(State.idle, status.state);
        try testing.expectEqual(!std.mem.eql(u8, status.name, "fake"), status.command_missing);
    }
    // A start that fails says so in its own words, which take the place of the check's.
    switch (try r.tools(a, "gone", null)) {
        .failed => {},
        else => return error.TestUnexpectedResult,
    }
    for (try r.statusesNow(a)) |status| {
        if (!std.mem.eql(u8, status.name, "gone")) continue;
        try testing.expect(status.state != .idle);
        try testing.expect(!status.command_missing);
    }
}

/// Whether the status of server `name` in `statuses` says its command is missing.
fn commandMissingOf(statuses: []const Status, name: []const u8) !bool {
    for (statuses) |status| if (std.mem.eql(u8, status.name, name)) return status.command_missing;
    return error.TestUnexpectedResult;
}

test "a reload checks the commands of the config it takes once the command check ran, and not before" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "gone", .command = "/no/such/folder/fx-mcp-server" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // Before the first frame asked for the check, a reload reads no command.
        var r: Runtime = undefined;
        try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
        defer r.deinit();
        _ = try r.reload(&after, &f.inherited);
        try testing.expect(!try commandMissingOf(try r.statusesNow(a), "gone"));
    }
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    try r.checkCommands();
    _ = try r.reload(&after, &f.inherited);
    const statuses = try r.statusesNow(a);
    try testing.expect(try commandMissingOf(statuses, "gone"));
    try testing.expect(!try commandMissingOf(statuses, "fake"));
    for (statuses) |status| try testing.expectEqual(State.idle, status.state);
}

test "the command check reads a shared server's command from the config it registered with the owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("cmdchk");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "gone", .command = "/no/such/folder/fx-mcp-server" },
    };
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(r.shared != null);
    try r.checkCommands();
    // The owner publishes before it answers a later request.
    _ = try r.knownTools(a, "fake");
    const statuses = try r.statusesNow(a);
    for (statuses) |status| try testing.expect(status.share_key != null);
    try testing.expect(try commandMissingOf(statuses, "gone"));
    try testing.expect(!try commandMissingOf(statuses, "fake"));
}

// The sign-in job passes its cancel so a login
// cancelled at exit never opens a listener or a browser.
test "a login cancelled before it is queued never reaches the owner and ends cancelled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    // The owner's first step for a login refuses a stdio server with
    // `error.NotHttp`, so `error.Cancelled` shows the owner never took it.
    var cancel: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Cancelled, r.login("fake", false, &cancel));
    try testing.expectError(error.NotHttp, r.login("fake", false, null));
}

test "retiredGoneWithin is true when no runtime is counted, and false at its limit while one still is" {
    // An earlier test's host may still be ending: wait for it, within a limit.
    try testing.expect(retiredGoneWithin(30_000));
    try testing.expect(retiredGoneWithin(0));

    retireStarted();
    var counted = true;
    defer if (counted) retireEnded();
    try testing.expect(!retiredGoneWithin(0));
    try testing.expect(!retiredGoneWithin(1));
    try testing.expect(!retiredGoneWithin(2 * retire_poll_ms));

    retireEnded();
    counted = false;
    try testing.expect(retiredGoneWithin(0));
}

test "while a retired host's servers stop, nothing starts a server, and a cancel still gets through" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "late", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try r.tools(a, "fake", null);

    const Caller = struct {
        fn call(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
        fn list(runtime: *Runtime, done: *std.atomic.Value(bool)) void {
            var la: std.heap.ArenaAllocator = .init(testing.allocator);
            defer la.deinit();
            const listed = runtime.tools(la.allocator(), "late", null) catch return;
            if (listed == .tools and listed.tools.len == 1) done.store(true, .release);
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.call, .{ &r, &cancel, &outcome });
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};

    retireStarted();
    var holding = true;
    defer if (holding) retireEnded();
    var listed: std.atomic.Value(bool) = .init(false);
    const lister = try std.Thread.spawn(.{}, Caller.list, .{ &r, &listed });
    // A cancel can't start a server, so it isn't held.
    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    try testing.expect(!listed.load(.acquire));
    try testing.expectEqual(State.idle, (try r.statuses(a))[1].state);

    retireEnded();
    holding = false;
    const ended_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    while ((try r.statuses(a))[1].state == .idle) std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    // Looked at again within 50 ms, not at the next idle wake a second later.
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - ended_ms < 500);
    lister.join();
    try testing.expect(listed.load(.acquire));
}

/// A runtime without an owner thread and a request on its queue that waits for a retired runtime and starts no server.
fn startWithHeldRequest(r: *Runtime, f: *Fixture, req: *Request) !void {
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    errdefer r.deinit();
    try r.queue.append(r.gpa, req);
}

test "a start held for a retired host looks again within the short nap, though its servers were gone before the nap" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    try startWithHeldRequest(&r, &f, &req);
    defer r.deinit();

    retireStarted();
    var retiring_held = true;
    defer if (retiring_held) retireEnded();
    // The owner drains while a retired runtime stops its servers: the start waits in the queue.
    _ = r.drain();
    try testing.expectEqual(@as(usize, 1), r.queue.items.len);
    // Its servers are gone before the owner reads how long to nap.
    retireEnded();
    retiring_held = false;
    try testing.expect(r.waitMs() <= retiring_wait_ms);
}

test "the owner naps as long as an idle one once the start it held has run" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    try startWithHeldRequest(&r, &f, &req);
    defer r.deinit();

    retireStarted();
    var retiring_held = true;
    defer if (retiring_held) retireEnded();
    _ = r.drain();
    retireEnded();
    retiring_held = false;
    // The next drain runs the start, and nothing is held any more.
    _ = r.drain();
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);
    try testing.expectEqual(@as(u32, idle_wait_ms), r.waitMs());
}

test "a call held while a retired host's servers stop ends when cancelled, and its server never starts" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const Caller = struct {
        fn call(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"late\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    retireStarted();
    var holding = true;
    defer if (holding) retireEnded();
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    var done: std.atomic.Value(bool) = .init(false);
    const caller = try std.Thread.spawn(.{}, Caller.call, .{ &r, &cancel, &outcome, &done });
    // Nothing may start a server yet, so the call waits in the queue.
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    const waited = !done.load(.acquire);
    cancel.store(true, .release);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 2_000;
    while (!done.load(.acquire) and std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    // Ended by the cancel, while the retired host's servers still stop.
    const ended_while_held = done.load(.acquire);
    retireEnded();
    holding = false;
    caller.join();
    try testing.expect(waited);
    try testing.expect(ended_while_held);
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try testing.expectEqual(State.idle, (try r.statuses(arena.allocator()))[0].state);
}

test "a replaced runtime still in use serves its calls, and holds the others until it's gone" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var old: Runtime = undefined;
    try old.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    var old_up = true;
    defer if (old_up) old.deinit();
    var next: Runtime = undefined;
    try next.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer next.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    old.retire();
    // What began on the old one finishes there, so its last user can let go.
    try testing.expectEqual(@as(usize, 1), (try old.tools(a, "fake", null)).tools.len);

    const Lister = struct {
        fn run(runtime: *Runtime, done: *std.atomic.Value(bool)) void {
            var la: std.heap.ArenaAllocator = .init(testing.allocator);
            defer la.deinit();
            const listed = runtime.tools(la.allocator(), "fake", null) catch return;
            if (listed == .tools and listed.tools.len == 1) done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const lister = try std.Thread.spawn(.{}, Lister.run, .{ &next, &done });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    try testing.expect(!done.load(.acquire));
    try testing.expectEqual(State.idle, (try next.statuses(a))[0].state);

    old.deinit();
    old_up = false;
    lister.join();
    try testing.expect(done.load(.acquire));
}

/// Server `name`'s process id, as the fake server says it.
fn pidOf(r: *Runtime, a: Allocator, name: []const u8) ![]const u8 {
    const result = try r.call(a, name, "echo", "{\"text\":\"pid\"}", null, null);
    if (result != .result) return error.TestUnexpectedResult;
    const at = std.mem.find(u8, result.result.content, "pid=") orelse return error.TestUnexpectedResult;
    const digits = result.result.content[at + 4 ..];
    return digits[0 .. std.mem.findNone(u8, digits, "0123456789") orelse digits.len];
}

/// Whether process `pid` still runs; the engine reaps its servers, so an
/// exited one is gone. A pid that does not name one process fails before the
/// probe: signal 0 to 0 or -1 would probe a whole group.
fn running(pid: std.posix.pid_t) !bool {
    std.posix.kill(try testing_pid.check(pid), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return true;
}

test "running refuses a pid that names no one process before it probes" {
    try testing.expectError(error.NotOneProcess, running(1));
    try testing.expectError(error.NotOneProcess, running(0));
    try testing.expectError(error.NotOneProcess, running(-1));
}

test "knownTools names only a list fx already holds, and never starts the server" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try r.knownTools(a, "fake") == .none);
    try testing.expect(try r.knownTools(a, "nobody") == .none);
    // Asking for the known list started nothing.
    try testing.expect((try r.statuses(a))[0].state != .ready);

    const listed = (try r.tools(a, "fake", null)).tools;
    const known = (try r.knownTools(a, "fake")).names;
    try testing.expectEqual(listed.len, known.len);
    try testing.expectEqualStrings(listed[0].name, known[0]);
}

test "knownTools names no tools of a server that needs a login, whatever list an earlier login left" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = (try r.tools(a, "fake", null)).tools;
    try testing.expect((try r.statuses(a))[0].tools_known);
    // A sign-out or a lost login sets the flag and keeps the list it read before
    // (`Runtime.signOutAfterLoginGone`); the owner reads it at the next request.
    r.flags[0].needs_login = true;
    try testing.expect((try r.statuses(a))[0].tools_known);
    try testing.expect(try r.knownTools(a, "fake") == .needs_login);
}

test "an idle server stops, keeps saying its tool count, a tool list comes from the kept list, and the next call starts it again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.idle_ms = 300;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Never started: no list is known yet.
    try testing.expect(!(try r.statuses(a))[0].tools_known);
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    const first = try testing_pid.parse(try pidOf(&r, a, "fake"));
    // Idle for 300 ms, then the stop: stdin closes and the fake exits.
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (try running(first)) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.IdleServerStillRunning;
        // Polls the server process's exit, bounded by the deadline above.
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    const stopped = (try r.statuses(a))[0];
    try testing.expectEqual(State.idle, stopped.state);
    // The count of its ready row stays: fx still knows the list (`status_words` says `idle · 1 tool · starts on demand`).
    try testing.expect(stopped.tools_known);
    try testing.expectEqual(@as(usize, 1), stopped.tools);

    // A toolbox search asks for every server's tools: the kept list answers,
    // and nothing starts.
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    try testing.expectEqual(State.idle, (try r.statuses(a))[0].state);

    // The next call starts a new process and gets its answer.
    const second = try testing_pid.parse(try pidOf(&r, a, "fake"));
    try testing.expect(second != first);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
}

test "a call in flight keeps an idle server up" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.idle_ms = 300;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pid = try testing_pid.parse(try pidOf(&r, a, "fake"));

    // The fake never answers a call that mentions "slow".
    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &cancel, &outcome });
    // Well past the idle limit, with the call in flight the whole time. A
    // fixed window is the point: the test proves the server did NOT stop in
    // it, which no event announces.
    try testing.io.sleep(.fromMilliseconds(1500), .awake);
    try testing.expect(try running(pid));
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);

    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
}

test "a call past the most calls its server's engine takes fails at once as ServerFull" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    // The fake never answers a call that mentions "slow", so a call holds its
    // place until it is cancelled.
    const Full = struct {
        count: std.atomic.Value(u32) = .init(0),
        first: std.Io.Event = .unset,
    };
    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), full: *Full) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            _ = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch |err| {
                if (err != error.ServerFull) return;
                _ = full.count.fetchAdd(1, .acq_rel);
                full.first.set(testing.io);
            };
        }
    };
    // One more call than the engine takes for one server.
    const calls = mcp.core.engine.max_calls + 1;
    var cancel: std.atomic.Value(bool) = .init(false);
    var full: Full = .{};
    var callers: [calls]std.Thread = undefined;
    for (&callers) |*caller| caller.* = try std.Thread.spawn(.{}, Caller.run, .{ &r, &cancel, &full });
    defer {
        cancel.store(true, .release);
        for (callers) |caller| caller.join();
    }

    try full.first.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    // Only the one past the limit ends; the others still hold their places.
    // A fixed window is the point: no event announces a refusal that never comes.
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(@as(u32, 1), full.count.load(.acquire));
}

test "the /mcp menu's rows pair each status with its own server's target, and a reload's new server list comes with its statuses" {
    const menu = @import("menu.zig");
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a_url = "https://a.example.invalid/mcp";
    const b_url = "https://b.example.invalid/mcp";
    const both = [_]mcp_contract.McpServerConfig{
        .{ .name = "a", .transport = .http, .url = a_url },
        .{ .name = "b", .transport = .http, .url = b_url },
    };
    const only_b = [_]mcp_contract.McpServerConfig{.{ .name = "b", .transport = .http, .url = b_url }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &both, &f.inherited, f.options(), false);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try menu.rowsOf(a, try r.statusesNow(a));
    try testing.expectEqual(@as(usize, 2), before.len);
    for (before, [_][]const u8{ "a", "b" }, [_][]const u8{ a_url, b_url }) |row, name, url| {
        try testing.expectEqualStrings(name, row.status.name);
        try testing.expectEqualStrings(url, row.target orelse return error.TestExpectedTarget);
    }

    // The owner takes a reload that drops `a`, and publishes nothing else: the menu, which a background reload
    // lets read at any time, already has only `b`.
    _ = try r.applyReload(&only_b, &f.inherited, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    try testing.expectEqual(@as(usize, 1), r.servers().len);
    const after = try menu.rowsOf(a, try r.statusesNow(a));
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqualStrings("b", after[0].status.name);
    try testing.expectEqualStrings(b_url, after[0].target orelse return error.TestExpectedTarget);
}

test "a token from the environment that a server's header carries is wiped from every block the runtime gives back" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The token reaches the runtime only through the map the test hands in,
    // never through fx's own environment.
    try f.inherited.put("WIPE_CHECK_MCP_TOKEN", "SECRET_MARK-env-token");
    const configs = [_]mcp_contract.McpServerConfig{.{
        .name = "web",
        .transport = .http,
        .url = "https://web.example.invalid/mcp",
        .bearer_token_env = @constCast("WIPE_CHECK_MCP_TOKEN"),
    }};
    var options = f.options();
    // With sharing on, the runtime keeps a copy of the engine configs too.
    options.share = .{ .fx_home = f.home, .spawn_owner = false };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        var r: Runtime = undefined;
        try r.startOwner(scan.allocator(), testing.io, &configs, &f.inherited, options, false);
        defer r.deinit();
        // A reload resolves the configs again.
        _ = try r.applyReload(&configs, &f.inherited, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    }
    try scan.expectWiped();
}

test "a reload that removes a server takes it out of the statuses in the same step, before it says the sign-in it ended" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const both = [_]mcp_contract.McpServerConfig{
        .{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" },
        .{ .name = "b", .transport = .http, .url = "https://b.example.invalid/mcp" },
    };
    const only_b = [_]mcp_contract.McpServerConfig{.{ .name = "b", .transport = .http, .url = "https://b.example.invalid/mcp" }};
    // What the statuses held when the sign-in's end was said: the shell says it, and `/trace` then reads them.
    const Said = struct {
        runtime: ?*Runtime = null,
        ended: usize = 0,
        a_listed: bool = false,

        fn notice(context: *anyopaque, n: Notice) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (n != .sign_in_failed) return;
            self.ended += 1;
            var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
            defer scratch.deinit();
            const statuses = self.runtime.?.statusesNow(scratch.allocator()) catch return;
            for (statuses) |s| if (std.mem.eql(u8, s.name, "a")) {
                self.a_listed = true;
            };
        }
    };
    var said: Said = .{};
    var options = f.options();
    options.notify = .{ .context = &said, .notice = Said.notice };
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &both, &f.inherited, options, false);
    defer r.deinit();
    said.runtime = &r;
    // `a` waits for its browser.
    var listener = try loopback.Listener.open(r.io, null);
    const l = r.gpa.create(Login) catch |err| {
        listener.close(r.io);
        return err;
    };
    l.* = .{ .runtime = &r, .server = 0, .name = r.resolved.servers[0].name, .listener = listener, .deadline_ms = r.nowMs() + 60_000, .open_browser = false };
    r.logins.append(r.gpa, l) catch |err| {
        l.listener.close(r.io);
        r.gpa.destroy(l);
        return err;
    };

    // The owner takes a reload that removes `a`, and no other publish follows.
    _ = try r.applyReload(&only_b, &f.inherited, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const statuses = try r.statusesNow(arena.allocator());
    try testing.expectEqual(@as(usize, 1), statuses.len);
    try testing.expectEqualStrings("b", statuses[0].name);
    // Its sign-in ended once, and by the time that was said, no status of `a` was left to read.
    try testing.expectEqual(@as(usize, 1), said.ended);
    try testing.expect(!said.a_listed);
}

test "a reload keeps a server whose config is the same on its process, and restarts the changed ones" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var one = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("one") }};
    var two = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("two") }};
    const before = [_]mcp_contract.McpServerConfig{
        .{ .name = "same", .command = f.server, .env = &one },
        .{ .name = "args", .command = f.server },
        .{ .name = "env", .command = f.server, .env = &one },
        .{ .name = "gone", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "same", null)).tools.len);
    const same = try pidOf(&r, a, "same");
    const args = try pidOf(&r, a, "args");
    const env = try pidOf(&r, a, "env");
    _ = try pidOf(&r, a, "gone");

    // The config is read afresh, so each environment is a new map; the same
    // variables still count as the same server.
    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "added", .command = f.server },
        .{ .name = "same", .command = f.server, .env = &one },
        .{ .name = "args", .command = f.server, .args = &.{"--new"} },
        .{ .name = "env", .command = f.server, .env = &two },
    };
    const done = try r.reload(&after, &f.inherited);
    try testing.expectEqualSlices(bool, &.{ false, true, false, false }, done.kept);
    try testing.expect(done.dropped);
    const statuses = try r.statuses(a);
    try testing.expectEqualStrings("added", statuses[0].name);
    try testing.expectEqual(State.idle, statuses[0].state);
    // Still up and listed, before anything asks it again.
    try testing.expectEqualStrings("same", statuses[1].name);
    try testing.expectEqual(State.ready, statuses[1].state);
    try testing.expectEqual(@as(usize, 1), statuses[1].tools);
    try testing.expectEqualStrings(same, try pidOf(&r, a, "same"));
    try testing.expect(!std.mem.eql(u8, args, try pidOf(&r, a, "args")));
    try testing.expect(!std.mem.eql(u8, env, try pidOf(&r, a, "env")));
    _ = try pidOf(&r, a, "added");
    try testing.expectEqual(CallResult.unknown_server, try r.call(a, "gone", "echo", "{}", null, null));

    // Taking only an added server drops nothing.
    var more: [5]mcp_contract.McpServerConfig = undefined;
    @memcpy(more[0..4], &after);
    more[4] = .{ .name = "late", .command = f.server };
    try testing.expect(!(try r.reload(&more, &f.inherited)).dropped);
    try testing.expectEqualStrings(same, try pidOf(&r, a, "same"));
}

test "a reload ends a call on a server it drops, and a call on a server it keeps goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = [_]mcp_contract.McpServerConfig{
        .{ .name = "kept", .command = f.server },
        .{ .name = "gone", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try r.tools(a, "kept", null);
    _ = try r.tools(a, "gone", null);

    const Caller = struct {
        server: []const u8,
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        ended: ?@FieldType(CallResult, "ended") = null,
        why: [128]u8 = undefined,
        why_len: usize = 0,

        fn run(c: *@This(), runtime: *Runtime) void {
            defer c.done.store(true, .release);
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), c.server, "echo", "{\"text\":\"slow\"}", &c.cancel, null) catch return;
            if (result != .ended) return;
            c.ended = result.ended;
            if (result.ended.why) |why| {
                c.why_len = @min(why.len, c.why.len);
                @memcpy(c.why[0..c.why_len], why[0..c.why_len]);
            }
        }
    };
    var kept: Caller = .{ .server = "kept" };
    var gone: Caller = .{ .server = "gone" };
    const kept_thread = try std.Thread.spawn(.{}, Caller.run, .{ &kept, &r });
    const gone_thread = try std.Thread.spawn(.{}, Caller.run, .{ &gone, &r });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "kept", .command = f.server }};
    _ = try r.reload(&after, &f.inherited);
    gone_thread.join();
    try testing.expectEqual(engine.Outcome.cancelled, gone.ended.?.outcome);
    // It reached the server, so it may have run there.
    try testing.expect(gone.ended.?.maybe_ran);
    try testing.expectEqualStrings("the MCP config changed, and fx stopped the server", gone.why[0..gone.why_len]);
    // The kept server's call is still out; only its cancel ends it.
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try testing.expect(!kept.done.load(.acquire));
    kept.cancel.store(true, .release);
    kept_thread.join();
    try testing.expectEqual(engine.Outcome.cancelled, kept.ended.?.outcome);
    try testing.expectEqual(@as(usize, 0), kept.why_len);
}

/// `testing_allocator.no_resize` that refuses every allocation from a chosen
/// one on. It counts on every thread, as a runtime's server tasks allocate on
/// theirs, which `std.testing.FailingAllocator` does not allow.
const FailingFromOn = struct {
    count: std.atomic.Value(usize) = .init(0),
    fail_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

    fn allocator(f: *FailingFromOn) Allocator {
        return .{ .ptr = f, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }

    /// Refuses the allocation `n` after the next one, and every one after it.
    fn failFrom(f: *FailingFromOn, n: usize) void {
        f.fail_at.store(f.count.load(.acquire) + n, .release);
    }

    fn heal(f: *FailingFromOn) void {
        f.fail_at.store(std.math.maxInt(usize), .release);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const f: *FailingFromOn = @ptrCast(@alignCast(context));
        if (f.count.fetchAdd(1, .acq_rel) >= f.fail_at.load(.acquire)) return null;
        return testing_allocator.no_resize.rawAlloc(len, alignment, ret_addr);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        testing_allocator.no_resize.rawFree(memory, alignment, ret_addr);
    }
};

/// Test only: runs the owner's steps until `req` has its result.
fn ownerStepsUntilDone(r: *Runtime, req: *const Request) !void {
    const deadline = io_mod.milliTimestamp() + 10_000;
    while (req.result == .none) {
        if (io_mod.milliTimestamp() > deadline) return error.Timeout;
        if (try r.engine.next(100)) |e| try r.onEvent(e);
    }
}

/// After a reload that kept "kept" and dropped "gone": the call out on "gone"
/// ended once, cancelled, as one that may have run, and its server is retired
/// once; the call out on "kept" goes on.
fn expectGoneDroppedOnce(r: *Runtime, slow: *const [2]Request, done: Reloaded) !void {
    try testing.expect(done.dropped);
    try testing.expectEqualSlices(bool, &.{true}, done.kept);
    try testing.expect(slow[0].result == .none);
    try testing.expect(slow[1].result == .call and slow[1].result.call == .ended);
    try testing.expectEqual(engine.Outcome.cancelled, slow[1].result.call.ended.outcome);
    try testing.expect(slow[1].result.call.ended.maybe_ran);
    // Nothing holds it any more, so nothing ends it again.
    var calls = r.calls.iterator();
    while (calls.next()) |entry| try testing.expect(entry.value_ptr.* != &slow[1]);
    var retired: usize = 0;
    for (r.engine.retired.items) |slot| retired += @intFromBool(std.mem.eql(u8, slot.config.name, "gone"));
    try testing.expectEqual(@as(usize, 1), retired);
}

test "a reload that runs out of memory at any allocation keeps every server running with its calls, and the next reload drops the server once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const names = [_][]const u8{ "kept", "gone" };
    const before = [_]mcp_contract.McpServerConfig{ .{ .name = "kept", .command = f.server }, .{ .name = "gone", .command = f.server } };
    const after = [_]mcp_contract.McpServerConfig{.{ .name = "kept", .command = f.server }};
    const no_pins: ModPinsArg = if (build_options.libfx) .{} else null;
    const no_root: ModsRootArg = if (build_options.libfx) .{} else null;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        errdefer std.debug.print("fail_index: {d}\n", .{fail_index});
        var failing: FailingFromOn = .{};
        var r: Runtime = undefined;
        try r.startOwner(failing.allocator(), testing.io, &before, &f.inherited, f.options(), false);
        defer r.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (names, 0..) |name, i| {
            try r.engine.needTools(name);
            try ownerStepsUntil(&r, i, .ready);
        }
        // A call on each server that the server notes and never answers, so it
        // is out when the reload runs, and no server writes meanwhile.
        const noted = f.slowCalls();
        var slow: [2]Request = undefined;
        for (&slow, names) |*req, name| {
            req.* = .{ .kind = .{ .call = .{ .server = name, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } }, .alloc = arena.allocator() };
            try r.handle(req);
        }
        const deadline = io_mod.milliTimestamp() + 10_000;
        while (f.slowCalls() < noted + 2) {
            if (io_mod.milliTimestamp() > deadline) return error.Timeout;
            // A bounded wait on the engine's bell, while the servers note the calls.
            if (try r.engine.next(10)) |e| try r.onEvent(e);
        }

        failing.failFrom(fail_index);
        const reloaded = r.applyReload(&after, &f.inherited, no_pins, no_root);
        failing.heal();
        if (reloaded) |done| {
            try expectGoneDroppedOnce(&r, &slow, done);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            // Nothing changed: both servers are listed, and both calls are out.
            try testing.expectEqual(@as(usize, 2), r.resolved.servers.len);
            for (&slow) |*req| try testing.expect(req.result == .none);
            // Each server still answers a new call.
            for (names) |name| {
                var req: Request = .{ .kind = .{ .call = .{ .server = name, .tool = "echo", .arguments = "{}" } }, .alloc = arena.allocator() };
                try r.handle(&req);
                try ownerStepsUntilDone(&r, &req);
                try testing.expect(req.result == .call and req.result.call == .result);
            }
            // The next reload takes, and drops "gone" once.
            try expectGoneDroppedOnce(&r, &slow, try r.applyReload(&after, &f.inherited, no_pins, no_root));
        }
    }
    try testing.expect(fail_index > 0);
}

test "two reloads in a row that fail in the engine keep a dropped server with its waiting call and shared slot, and the next reload drops each once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("twofail");
    defer freeSharedHome(home);
    // "kept" and "gone" run in this session. "pooled" is shared, and no owner
    // runs, so its slot stays with no task on it.
    const before = [_]mcp_contract.McpServerConfig{
        .{ .name = "kept", .command = f.server, .shared = false },
        .{ .name = "gone", .command = f.server, .shared = false },
        .{ .name = "pooled", .command = f.server },
    };
    const after = [_]mcp_contract.McpServerConfig{.{ .name = "kept", .command = f.server, .shared = false }};
    const names = [_][]const u8{ "kept", "gone" };
    const no_pins: ModPinsArg = if (build_options.libfx) .{} else null;
    const no_root: ModsRootArg = if (build_options.libfx) .{} else null;
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        errdefer std.debug.print("fail_index: {d}\n", .{fail_index});
        var failing: FailingFromOn = .{};
        var r: Runtime = undefined;
        try r.startOwner(failing.allocator(), testing.io, &before, &f.inherited, options, false);
        defer r.deinit();
        try testing.expect(r.shared != null and r.shared.?.has("pooled"));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (names, 0..) |name, i| {
            try r.engine.needTools(name);
            try ownerStepsUntil(&r, i, .ready);
        }
        // A call on each local server that the server notes and never
        // answers, so it is out when the reloads run, and no server writes
        // meanwhile.
        const noted = f.slowCalls();
        var slow: [2]Request = undefined;
        for (&slow, names) |*req, name| {
            req.* = .{ .kind = .{ .call = .{ .server = name, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } }, .alloc = arena.allocator() };
            try r.handle(req);
        }
        const deadline = io_mod.milliTimestamp() + 10_000;
        while (f.slowCalls() < noted + 2) {
            if (io_mod.milliTimestamp() > deadline) return error.Timeout;
            // A bounded wait on the engine's bell, while the servers note the calls.
            if (try r.engine.next(10)) |e| try r.onEvent(e);
        }

        // Only the engine's own allocations fail, so each failure lands in
        // `engine.reload`, after every step the runtime takes before it. The
        // first reload fails at the chosen allocation, the second at the
        // engine's first one, which every reload makes.
        const runtime_gpa = r.engine.gpa;
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            var engine_failing: FailingFromOn = .{};
            engine_failing.failFrom(if (attempt == 0) fail_index else 0);
            r.engine.gpa = engine_failing.allocator();
            const reloaded = r.applyReload(&after, &f.inherited, no_pins, no_root);
            r.engine.gpa = runtime_gpa;
            if (reloaded) |done| {
                // Past the engine's last allocation the first reload takes.
                try testing.expectEqual(@as(usize, 0), attempt);
                try expectGoneDroppedOnce(&r, &slow, done);
                try testing.expect(!r.shared.?.has("pooled"));
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                // Nothing changed: every server is listed, both calls are out,
                // and the shared slot stays.
                try testing.expectEqual(@as(usize, 3), r.resolved.servers.len);
                for (&slow) |*req| try testing.expect(req.result == .none);
                try testing.expect(r.shared.?.has("pooled"));
                // Each local server still answers a new call.
                for (names) |name| {
                    var req: Request = .{ .kind = .{ .call = .{ .server = name, .tool = "echo", .arguments = "{}" } }, .alloc = arena.allocator() };
                    try r.handle(&req);
                    try ownerStepsUntilDone(&r, &req);
                    try testing.expect(req.result == .call and req.result.call == .result);
                }
            }
        } else {
            // The next reload takes: the waiting call on "gone" ends once,
            // "gone" is retired once, and the shared slot goes.
            try expectGoneDroppedOnce(&r, &slow, try r.applyReload(&after, &f.inherited, no_pins, no_root));
            try testing.expect(!r.shared.?.has("pooled"));
            continue;
        }
        break;
    }
    try testing.expect(fail_index > 0);
}

test "a changed server's new process starts only once the old one is gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "slow-exit", .command = f.server, .args = &.{"linger"} }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try testing_pid.parse(try pidOf(&r, a, "slow-exit"));

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "slow-exit", .command = f.server, .args = &.{ "linger", "again" } }};
    const reloaded_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    _ = try r.reload(&after, &f.inherited);
    const new = try testing_pid.parse(try pidOf(&r, a, "slow-exit"));
    try testing.expect(new != old);
    // The old one lingers a second after its stdin ends; the new one waited.
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - reloaded_ms >= 900);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(old, @fromBackingInt(@intCast(0))));
}

test "an answer to a withdrawn 2025 question reaches no one, and the next question gets its own" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    // The user answers whichever question is on screen, naming it. Q1 is
    // withdrawn, so its answer is refused if it was shown in time, and it
    // is never shown if the withdrawal came first.
    const User = struct {
        fn ask(_: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8 {
            const which = if (std.mem.find(u8, question.input_requests_json, "\"Q2\"") != null) "Q2" else "Q1";
            return try alloc.print("{{\"elicitation\":{{\"action\":\"accept\",\"content\":{{\"name\":\"for-{s}\"}}}}}}", .{which});
        }
    };
    var user: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"withdraw\"}", null, .{ .context = &user, .ask = User.ask });
    try testing.expect(result == .result);
    try testing.expect(std.mem.find(u8, result.result.content, "e2=for-Q2") != null);
    try testing.expect(std.mem.find(u8, result.result.content, "e1 ") == null);
}

test "a failure says how the process ended, what it wrote instead of MCP, and its last stderr lines" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFailure(&w, "process", .{ .code = 7 }, null, "npm error code E401 / npm error Incorrect or missing password.");
    try testing.expectEqualStrings("its process exited with code 7; its last stderr lines: \"npm error code E401 / npm error Incorrect or missing password.\"", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "initialize_failed", .{ .signal = 15 }, "not json", null);
    try testing.expectEqualStrings("it refused or never answered fx's initialize request; its process exited on signal 15; it wrote \"not json\" instead of MCP", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "FileNotFound", null, null, null);
    try testing.expectEqualStrings("its command was not found", w.buffered());
}

test "a server whose trusted roots did not load says why in the words fx uses for a model request" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFailure(&w, "SslCertFileUnusable", null, null, null);
    try testing.expectEqualStrings("SSL_CERT_FILE is set but could not be read or has no certificate", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "CertificateBundleLoadFailure", null, null, null);
    try testing.expectEqualStrings("couldn't load trusted certificates", w.buffered());
}

test "a question no call can show is answered cancel, and the server goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // fx can take questions, but this call has no one to ask.
    const result = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"confirm\"}", null, null);
    try testing.expect(result == .result);
    try testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"c1=cancel\"}]", result.result.content);
}

test "after a terminal hang-up, a question gets the null answer at once and the terminal is not asked again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    const Hangup = struct {
        fn ask(context: *anyopaque, _: Allocator, _: Question) anyerror!?[]u8 {
            const asks: *u8 = @ptrCast(@alignCast(context));
            asks.* += 1;
            return error.TerminalHungUp;
        }
    };
    var asks: u8 = 0;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, .{ .context = &asks, .ask = Hangup.ask }));
    try testing.expectEqual(@as(u8, 1), asks);
    try testing.expect(req.question == null);

    // A second question after the hang-up is answered null, and nobody is asked.
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 2 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, null));
    try testing.expectEqual(@as(u8, 1), asks);
    try testing.expect(req.question == null);
}

test "a hang-up in a URL wait ends the call even when its URLs completed, and the tool is not called again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true, .url = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var stopped = false;
    defer if (!stopped) r.deinit();

    // The user accepts the URL, the server completes it, and the terminal then hangs up.
    const Hangup = struct {
        fn ask(context: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8 {
            const asks: *u8 = @ptrCast(@alignCast(context));
            asks.* += 1;
            const signal = question.url_wait orelse return try alloc.dupe(u8, "{\"a0\":{\"action\":\"accept\"}}");
            const completed: *tool_mcp_runtime.LegacyUrlCompletionSignal = @constCast(signal);
            completed.status.store(.completed, .release);
            completed.wake.store(true, .release);
            return error.TerminalHungUp;
        }
    };
    var asks: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.TerminalHungUp, r.call(arena.allocator(), "fake", "echo", "{\"text\":\"urlwait\"}", null, .{ .context = &asks, .ask = Hangup.ask }));
    r.deinit();
    stopped = true;
    try testing.expectEqual(@as(u8, 2), asks);
    // The server reads its input until the runtime closes it, so every call it got is counted by now.
    try testing.expectEqual(@as(usize, 1), f.urlCalls());
}

test "a hang-up whose answer cannot be queued for lack of memory still reports the hang-up, and the trace says the answer was dropped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const trace_path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "trace.log" });
    defer testing.allocator.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(testing.allocator, trace_path);

    // No owner runs here: askWaiting uses only the mutex, the allocator, and, when it posts, the queue.
    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    const Hangup = struct {
        fn ask(_: *anyopaque, _: Allocator, _: Question) anyerror!?[]u8 {
            return error.TerminalHungUp;
        }
    };
    var user: u8 = 0;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, .{ .context = &user, .ask = Hangup.ask }));
    try testing.expect(req.question == null);

    var file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer file.close(testing.io);
    const trace = try io_mod.readFileToEnd(testing.allocator, &file, 8192);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer dropped server=fake reason=out of memory") != null);
}

/// Points the debug trace at `trace.log` in `dir`; the caller frees the path it returns.
fn startTrace(dir: std.Io.Dir) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(testing.allocator, dir, ".");
    defer testing.allocator.free(root);
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "trace.log" });
    debug_trace.resetForTest();
    try debug_trace.configureForTest(testing.allocator, path);
    return path;
}

/// The trace file's text; the caller frees it.
fn readTrace(path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    return io_mod.readFileToEnd(testing.allocator, &file, 8192);
}

test "answer text out of memory: the server still gets a decline and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    // Allocation 0 is the scratch arena's, 1 the reply, 2 the answer copy. A failing allocator stays failed,
    // so the queue gets its room before the call and the post allocates nothing.
    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 2 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.queue = .empty;
    try r.queue.ensureTotalCapacity(testing.allocator, 1);
    defer r.queue.deinit(testing.allocator);
    var user: u8 = 0;
    const Refuse = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return false;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    try r.engine.init(testing.io, testing.allocator, .{ .context = &user, .allow = &Refuse.allow, .log = &Refuse.log }, .{ .client = .{ .info = .{ .name = "fx", .version = "test" } } }, &.{});
    defer r.engine.deinit();
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    const reply = r.queue.pop() orelse return error.TestExpectedReply;
    try testing.expect(reply.kind.answer.json == null);
    r.finish(reply, .ok);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer text dropped server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

test "answer post out of memory: the request finishes and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    // Allocation 1 is the reply, 2 the answer copy, 3 the queue's first room: the post fails there.
    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 3 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    var user: u8 = 0;
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer not queued server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

test "answer post stopped: the request finishes and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{});
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = true;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    var user: u8 = 0;
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer not queued server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

/// Runs `awaitBrowser` on one browser return, with allocation `fail_index` failing and the runtime
/// stopping when `stopping`. Returns the trace text, which the caller frees. It fails the test when
/// the trace shows the callback's URL or code, or when the queue took the request.
fn awaitDroppedCallback(fail_index: usize, stopping: bool) ![]u8 {
    const callback_code = "CB-SECRET-7";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = fail_index });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = stopping;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    // The login owns the listener, which `awaitBrowser` closes once it takes the return.
    var login: Login = .{ .runtime = &r, .server = 0, .name = "fake", .listener = try loopback.Listener.open(testing.io, null), .deadline_ms = 0, .open_browser = false };
    defer login.listener.close(testing.io);
    login.listener.expect(testing.io, "https://as.example/authorize?response_type=code&client_id=c&state=s1");
    // The browser's return waits in the listener's backlog until `awaitBrowser` accepts it.
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", login.listener.port);
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out: [256]u8 = undefined;
    var writer = stream.writer(testing.io, &out);
    try writer.interface.print("GET /callback?code={s}&state=s1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{callback_code});
    try writer.interface.flush();

    try Runtime.awaitBrowser(&login);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const url = try testing.allocator.print("http://127.0.0.1:{d}/callback?code={s}&state=s1", .{ login.listener.port, callback_code });
    defer testing.allocator.free(url);
    const trace = try readTrace(trace_path);
    errdefer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, callback_code) == null);
    try testing.expect(std.mem.find(u8, trace, url) == null);
    return trace;
}

test "sign-in callback create out of memory: the trace names the drop, and nothing leaks" {
    const trace = try awaitDroppedCallback(4, false);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=out of memory") != null);
}

test "sign-in callback post out of memory: the trace names the drop, and nothing leaks" {
    // Allocations 0 to 3 are the listener's accept and the URL's growth (`no_resize` counts each growth),
    // 4 the request, 5 the queue's first room.
    const trace = try awaitDroppedCallback(5, false);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=out of memory") != null);
}

test "sign-in callback post stopped: the trace names the drop, and nothing leaks" {
    const trace = try awaitDroppedCallback(std.math.maxInt(usize), true);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=stopped") != null);
}

test "cancel not sent out of memory: the trace names the drop, and the call still ends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    // The queue has room for the call, so the cancel is the first allocation that fails.
    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.active = .init(0);
    r.queue = .empty;
    try r.queue.ensureTotalCapacityPrecise(testing.allocator, 1);
    defer r.queue.deinit(testing.allocator);
    var user: u8 = 0;
    const Refuse = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return false;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    try r.engine.init(testing.io, testing.allocator, .{ .context = &user, .allow = &Refuse.allow, .log = &Refuse.log }, .{ .client = .{ .info = .{ .name = "fx", .version = "test" } } }, &.{});
    defer r.engine.deinit();
    // No owner runs here, so the progress callback, which comes after the call
    // is queued and before its cancel is read, cancels it and ends the wait,
    // and the cancel is tried once. A call cancelled before it is queued is
    // never queued, so its cancel is never sent.
    const Finish = struct {
        req: *Request,
        cancel: *std.atomic.Value(bool),
        fn note(context: *anyopaque, _: mcp_contract.Progress) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cancel.store(true, .release);
            self.req.done.set(testing.io);
        }
    };
    var finish: Finish = undefined;
    var req: Request = .{
        .kind = .{ .call = .{ .server = "fake", .tool = "echo", .arguments = "{\"secret\":\"CALL-ARG-11\"}" } },
        .alloc = testing.allocator,
        .progress = .{ .context = &finish, .callback = Finish.note },
        .note = .{ .progress = 0 },
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    finish = .{ .req = &req, .cancel = &cancel };
    try r.submit(&req, &cancel);
    try testing.expectEqual(@as(usize, 1), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP cancel not sent server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "CALL-ARG-11") == null);
}

/// A runtime that is stopping, with an empty queue, for a test that queues requests and drains them.
fn stoppingRuntime(r: *Runtime) void {
    r.gpa = testing.allocator;
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = true;
    r.holding = false;
    r.queue = .empty;
}

test "stopping drops a queued answer: the trace names the drop, and the answer text stays out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var r: Runtime = undefined;
    stoppingRuntime(&r);
    defer r.queue.deinit(testing.allocator);
    const reply = try testing.allocator.create(Request);
    reply.* = .{
        .kind = .{ .answer = .{
            .pending = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } },
            .json = try testing.allocator.dupe(u8, "ANSWER-TEXT-9"),
        } },
        .alloc = testing.allocator,
        .owned = true,
    };
    try r.queue.append(testing.allocator, reply);
    try testing.expect(r.drain());
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP request dropped kind=answer server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-9") == null);
}

test "stopping drops a queued sign-in callback: the trace names the drop, and the callback stays out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    const url = "https://as.example/callback?code=CB-SECRET-12&state=s12";
    var r: Runtime = undefined;
    stoppingRuntime(&r);
    defer r.queue.deinit(testing.allocator);
    const reply = try testing.allocator.create(Request);
    reply.* = .{
        .kind = .{ .finish_login = .{ .server = "fake", .url = url } },
        .alloc = testing.allocator,
        .owned = true,
        .owned_url = try testing.allocator.dupe(u8, url),
    };
    try r.queue.append(testing.allocator, reply);
    try testing.expect(r.drain());
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP request dropped kind=finish_login server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "CB-SECRET-12") == null);
    try testing.expect(std.mem.find(u8, trace, url) == null);
}

/// Hands the owner a sign-in callback for `server` with no sign-in running, and returns the trace
/// text, which the caller frees. It fails the test when the trace shows the callback's URL or code.
fn finishLoginWithoutSignIn(server: []const u8) ![]u8 {
    const url = "https://as.example/callback?code=CB-SECRET-13&state=s13";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    const req = try testing.allocator.create(Request);
    req.* = .{
        .kind = .{ .finish_login = .{ .server = server, .url = url } },
        .alloc = testing.allocator,
        .owned = true,
        .owned_url = try testing.allocator.dupe(u8, url),
    };
    try r.handle(req);

    const trace = try readTrace(trace_path);
    errdefer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, url) == null);
    try testing.expect(std.mem.find(u8, trace, "CB-SECRET-13") == null);
    return trace;
}

test "sign-in callback for an unknown server: the trace names the drop, and the callback stays out" {
    const trace = try finishLoginWithoutSignIn("missing");
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=missing reason=unknown server") != null);
}

test "sign-in callback with no sign-in running: the trace names the drop, and the callback stays out" {
    const trace = try finishLoginWithoutSignIn("fake");
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=not signing in") != null);
}

test "a login another fx dropped, with the record of why, needs a login and says why, and its server is not asked" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(testing.allocator, key, credential);
    // Dec 6 2025 at 18:20 UTC, the zone tests read local time in.
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 401, .at_ms = 1_765_045_200_000 };
    try testing.expect(try store.removeIfSame(testing.allocator, key, credentials.digest(credential), refused));
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
        .{ .name = "none", .transport = .http, .url = "https://none.example.invalid/mcp" },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const got = try r.statuses(a);
    try testing.expect(got[0].needs_login and !got[0].signed_in);
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, got[0].reason.kind);
    try testing.expectEqual(@as(u16, 401), got[0].reason.status);
    try testing.expectEqualStrings("The sign-in server refused to renew the saved login (HTTP 401, invalid_grant) on Dec 6 at 18:20.", got[0].last_error.?);
    try testing.expectEqualStrings("The sign-in server refused to renew the saved login (HTTP 401, invalid_grant).", (try r.loginReason(a, "web")).?);
    // A server with no record and no login is only idle.
    try testing.expect(!got[1].needs_login);
    try testing.expect(try r.loginReason(a, "none") == null);
    // Its tools wait for a login: the request ends at once, with nothing sent to an address that never answers.
    try testing.expect((try r.tools(a, "web", null)) == .needs_login);
}

test "a server a reload adds, with no saved login and a record of why the last was dropped, needs a login and says why, and its server is not asked" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(testing.allocator, key, credential);
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try testing.expect(try store.removeIfSame(testing.allocator, key, credentials.digest(credential), refused));
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "none", .transport = .http, .url = "https://none.example.invalid/mcp" }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try r.statuses(a);

    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "none", .transport = .http, .url = "https://none.example.invalid/mcp" },
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
    };
    _ = try r.reload(&after, &f.inherited);
    const got = try r.statuses(a);
    try testing.expectEqualStrings("web", got[1].name);
    try testing.expect(got[1].needs_login and !got[1].signed_in);
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, got[1].reason.kind);
    try testing.expectEqualStrings("The sign-in server refused to renew the saved login (invalid_grant) on Dec 6 at 18:20.", got[1].last_error.?);
    try testing.expect(!got[0].needs_login);
    // Its tools wait for a login: the request ends at once, with nothing sent to an address that never answers.
    try testing.expect((try r.tools(a, "web", null)) == .needs_login);
}

test "a tool list after another fx logged out of a stepped-up login goes by the flags the pick-up left, as the status does" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(testing.allocator, key, credential);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    // The login asked for more scopes: it still works for what it had, so the server needs a login and holds one.
    r.flags[0] = .{ .needs_login = true, .signed_in = true, .tried = credentials.digest(credential) };
    r.flags[0].login.set(.{ .kind = .more_scopes, .at_ms = 1_765_045_200_000 });
    // Another fx logs out of it: no login is saved, and no record of a drop.
    try testing.expect(try store.remove(testing.allocator, key));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var req: Request = .{ .kind = .{ .tools = "web" }, .alloc = arena.allocator() };
    try r.handle(&req);
    // This fx signs out too, and needs no login it knows of: the tool list is asked for, not refused for one.
    try testing.expect(!r.flags[0].needs_login and !r.flags[0].signed_in);
    const refused = switch (req.result) {
        .tools => |t| t == .needs_login,
        else => false,
    };
    try testing.expect(!refused);
    // It waits for the list; nothing will answer the address, so it ends here.
    try testing.expect(req.result == .none);
    r.endToolWaiters(0, .failed);
}

test "prepare leaves a server that needs a login or is signing in idle and starts normal ones" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    const alloc = testing.allocator;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const saved_login = "{\"access\":\"b1\",\"refresh\":\"rb1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://web.example.invalid/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"https://web.example.invalid/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";

    // 1. needs_login (ordinary and step-up): prepare and prepareUnlisted keep the server idle.
    for ([_]bool{ false, true }) |signed_in| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var r: Runtime = undefined;
        try r.startOwner(alloc, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        r.flags[0] = .{ .needs_login = true, .signed_in = signed_in };
        try r.prepare("web");
        try testing.expect(!r.drain());
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);

        try r.prepareUnlisted();
        try testing.expect(!r.drain());
        try testing.expect(!r.drain());
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);

        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        var tools_req: Request = .{ .kind = .{ .tools = "web" }, .alloc = arena.allocator() };
        try r.handle(&tools_req);
        r.flush();
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);
        const refused = switch (tools_req.result) {
            .tools => |t| t == .needs_login,
            else => false,
        };
        try testing.expect(refused);
    }

    // 2. needs_login with a new login saved by another fx: prepare stays idle without reading
    //    the store, and the following .tools call picks up the saved login and starts fetching.
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const store: credentials.Store = .{ .home = f.home, .backend = .file };
        try store.put(alloc, key, saved_login);
        var r: Runtime = undefined;
        try r.startOwner(alloc, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        r.flags[0].needs_login = true;
        try r.prepare("web");
        try testing.expect(!r.drain());
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);
        try testing.expect(r.flags[0].needs_login);

        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        var tools_req: Request = .{ .kind = .{ .tools = "web" }, .alloc = arena.allocator() };
        try r.handle(&tools_req);
        try testing.expect(!r.flags[0].needs_login and r.flags[0].signed_in);
        try testing.expect(r.statusOf(0).?.phase != .idle);
        r.endToolWaiters(0, .failed);
        r.flush();
    }

    // 3. Active browser sign-in (with needs_login false and true): prepare leaves the server idle.
    for ([_]bool{ false, true }) |needs_login| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var r: Runtime = undefined;
        try r.startOwner(alloc, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        r.flags[0].needs_login = needs_login;
        var listener = try loopback.Listener.open(r.io, null);
        const l = r.gpa.create(Login) catch |err| {
            listener.close(r.io);
            return err;
        };
        l.* = .{ .runtime = &r, .server = 0, .name = r.resolved.servers[0].name, .listener = listener, .deadline_ms = r.nowMs() + 60_000, .open_browser = false };
        r.logins.append(r.gpa, l) catch |err| {
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        try r.prepare("web");
        try testing.expect(!r.drain());
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);
        r.endLogin(0);
    }

    // 4. needs_login with unread store: prepare stays idle and does not clear unread.
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var r: Runtime = undefined;
        try r.startOwner(alloc, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        r.flags[0] = .{ .needs_login = true, .unread = true };
        r.store_unread = error.CredentialStoreUnreadable;
        try r.prepare("web");
        try testing.expect(!r.drain());
        try testing.expectEqual(engine.Phase.idle, r.statusOf(0).?.phase);
        try testing.expect(r.flags[0].unread);
    }

    // 4. Normal server (needs_login == false, no active sign-in): prepare still starts connecting.
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var r: Runtime = undefined;
        try r.startOwner(alloc, testing.io, &configs, &f.inherited, f.options(), false);
        defer r.deinit();
        try r.prepare("web");
        try testing.expect(!r.drain());
        try testing.expect(r.statusOf(0).?.phase != .idle);
    }
}

test "a login another fx logged out of keeps what the server's connect attempts did" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(testing.allocator, key, credential);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    // A stepped-up login whose server's connect attempts failed.
    r.flags[0] = .{ .needs_login = true, .signed_in = true, .tried = credentials.digest(credential), .attempts = .{ .failed = true } };
    r.flags[0].login.set(.{ .kind = .more_scopes, .at_ms = 1_765_045_200_000 });
    // Another fx logs out of it, and this fx signs out too when it next asks for the tools.
    try testing.expect(try store.remove(testing.allocator, key));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var req: Request = .{ .kind = .{ .tools = "web" }, .alloc = arena.allocator() };
    try r.handle(&req);
    try testing.expect(!r.flags[0].needs_login and !r.flags[0].signed_in);
    // It still keeps failing until an attempt makes it ready.
    try testing.expect(r.flags[0].attempts.failed and !r.flags[0].attempts.ready);
    r.endToolWaiters(0, .failed);
}

test "only a server with no saved login takes the reason from the record of a drop" {
    // A saved login it doesn't use, or a store it can't read, says nothing of a drop: the record
    // is read only right after the store said no login is saved (`credentials.Store.droppedRecord`).
    try testing.expect(Runtime.whyFromRecord(.none_saved, .none));
    try testing.expect(!Runtime.whyFromRecord(.kept_out, .none));
    try testing.expect(!Runtime.whyFromRecord(.unread, .none));
    try testing.expect(!Runtime.whyFromRecord(.taken, .none));
    // A reason this fx saw itself stays.
    try testing.expect(!Runtime.whyFromRecord(.none_saved, .login_refused));
}

test "a server that still holds its login signs out when the saved copy is gone, and only then" {
    const digest: [32]u8 = @splat(7);
    // A step-up keeps the login for what it had, so the server needs a login and still holds one.
    const stepped_up: Runtime.Flags = .{ .needs_login = true, .signed_in = true, .tried = digest };
    try testing.expect(Runtime.lostHeldLogin(.none_saved, stepped_up));
    // A saved login it holds, or one it can't use, or a store it can't read, says nothing of its own being gone.
    try testing.expect(!Runtime.lostHeldLogin(.kept_out, stepped_up));
    try testing.expect(!Runtime.lostHeldLogin(.unread, stepped_up));
    // A login this fx dropped itself is gone from it already; one it never saved isn't its own.
    try testing.expect(!Runtime.lostHeldLogin(.none_saved, .{ .needs_login = true, .tried = digest }));
    try testing.expect(!Runtime.lostHeldLogin(.none_saved, .{ .needs_login = true, .signed_in = true }));
}

test "a server whose sign-in replaced a saved login it couldn't save over signs out when that login is gone" {
    const digest: [32]u8 = @splat(7);
    // A stepped-up login from a sign-in whose save failed: no saved login is its own, but it replaced one.
    const replaced: Runtime.Flags = .{ .needs_login = true, .signed_in = true, .replaced = digest };
    try testing.expect(Runtime.lostHeldLogin(.none_saved, replaced));
    try testing.expect(!Runtime.lostHeldLogin(.kept_out, replaced));
    // One that replaced nothing can't tell a logout from a store that was empty.
    try testing.expect(!Runtime.lostHeldLogin(.none_saved, .{ .needs_login = true, .signed_in = true }));
}

test "a login another fx logged out of leaves a server signed out, and one it dropped needs a login and says why" {
    const logged_out = Runtime.flagsAfterLoginGone(null);
    try testing.expect(!logged_out.needs_login and !logged_out.signed_in);
    try testing.expectEqual(login_words.Reason.Kind.none, logged_out.login.kind);
    const digest: [32]u8 = @splat(7);
    const record = dropped_logins.Record.of(dropped_logins.keyHex(digest), .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 }).?;
    const dropped = Runtime.flagsAfterLoginGone(record);
    try testing.expect(dropped.needs_login and !dropped.signed_in and dropped.tried == null);
    const why = dropped.login.view();
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, why.kind);
    try testing.expectEqualStrings("invalid_grant", why.code.?);
    try testing.expectEqual(@as(u16, 400), why.status);
    try testing.expectEqual(@as(?i64, 1_765_045_200_000), why.at_ms);
}

test "saved credentials load on the owner thread, and statuses wait for them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, .{ .name = "web", .url = "https://web.example.invalid/mcp" }, "{\"access\":\"w1\"}");
    try store.put(testing.allocator, .{ .name = "moved", .url = "https://old.example.invalid/mcp" }, "{\"access\":\"m1\"}");
    // A project server takes only the login saved under its workspace.
    try store.put(testing.allocator, .{ .name = "team", .url = "https://team.example.invalid/mcp" }, "{\"access\":\"profile\"}");
    try store.put(testing.allocator, .{ .name = "repo", .url = "https://repo.example.invalid/mcp", .workspace = "/Users/example/repo" }, "{\"access\":\"r1\"}");
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
        // A credential saved for another URL is not this server's.
        .{ .name = "moved", .transport = .http, .url = "https://new.example.invalid/mcp" },
        .{ .name = "none", .transport = .http, .url = "https://none.example.invalid/mcp" },
        .{ .name = "fake", .command = f.server },
        .{ .name = "team", .transport = .http, .url = "https://team.example.invalid/mcp", .source = .workspace, .scope = .workspace, .workspace_admission = .approved },
        .{ .name = "repo", .transport = .http, .url = "https://repo.example.invalid/mcp", .source = .workspace, .scope = .workspace, .workspace_admission = .approved },
    };
    var options = f.options();
    options.workspace_root = "/Users/example/repo";
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try r.statuses(arena.allocator());
    try testing.expect(got[0].signed_in);
    try testing.expect(!got[1].signed_in);
    try testing.expect(!got[2].signed_in);
    try testing.expect(!got[3].signed_in);
    try testing.expect(!got[4].signed_in);
    try testing.expect(got[5].signed_in);
    try testing.expectEqual(State.idle, got[0].state);
}

test "stdio-only MCP startup skips credential store detection and snapshot" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    var options = f.options();
    options.credentials = .{ .detect = f.home };
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try r.statuses(arena.allocator());
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(State.idle, got[0].state);
    try testing.expect(r.options.credentials == .detect);

    const fx_dir = try std.Io.Dir.path.join(arena.allocator(), &.{ f.home, ".fx" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, fx_dir, .{}));
}

test "stdio-only MCP startup resolves credential store lazily on HTTP reload without dangling home" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const home_arg = try testing.allocator.dupe(u8, f.home);
    var home_freed = false;
    defer if (!home_freed) testing.allocator.free(home_arg);
    const ws_arg = try testing.allocator.dupe(u8, f.home);
    var ws_freed = false;
    defer if (!ws_freed) testing.allocator.free(ws_arg);

    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    var options = f.options();
    options.credentials = .{ .detect = home_arg };
    options.workspace_root = ws_arg;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = try r.statuses(a);
    try testing.expectEqual(@as(usize, 1), initial.len);
    try testing.expect(r.options.credentials == .detect);

    testing.allocator.free(home_arg);
    home_freed = true;
    testing.allocator.free(ws_arg);
    ws_freed = true;

    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
    };
    _ = try r.reload(&after, &f.inherited);
    const reloaded = try r.statuses(a);
    try testing.expectEqual(@as(usize, 2), reloaded.len);
    try testing.expect(r.options.credentials == .store);
    try testing.expectEqualStrings(f.home, r.options.credentials.store.home);
    try testing.expectEqualStrings("web", reloaded[1].name);
    try testing.expectEqual(State.idle, reloaded[1].state);
}

test "held servers say why, and unknown names and stdio logins are refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "off", .command = f.server, .enabled = false },
        .{ .name = "pending", .command = f.server, .source = .workspace, .workspace_admission = .pending },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const statuses_ = try r.statuses(a);
    try testing.expectEqual(State.idle, statuses_[0].state);
    try testing.expectEqual(State.disabled, statuses_[1].state);
    try testing.expectEqual(State.waiting_for_approval, statuses_[2].state);
    try testing.expectEqualStrings("the project server is waiting for approval", (try r.tools(a, "pending", null)).failed);
    try testing.expect((try r.tools(a, "nope", null)) == .unknown_server);
    try testing.expectError(error.Held, r.call(a, "off", "echo", null, null, null));
    try testing.expectError(error.NotHttp, r.login("fake", false, null));
    try testing.expectError(error.UnknownServer, r.logout("nope", .hold, null));
}

test "a sign-out removes the tool names fx kept for the server, so the next login shows none of them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try std.Io.Dir.path.join(testing.allocator, &.{ f.home, "mcp-tools" });
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "http://127.0.0.1:1/mcp" }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    const key = r.servers()[0].list_key.?;
    try saved_tool_names.write(testing.allocator, dir, key, &.{"search"});

    _ = try r.logout("web", .hold, null);
    try testing.expect((try saved_tool_names.read(testing.allocator, dir, key)) == null);
}

/// Test only: runs the owner's steps until server `i` holds a list it accepted, then publishes.
fn ownerStepsUntilListed(r: *Runtime, i: usize) !void {
    const deadline = io_mod.milliTimestamp() + 10_000;
    while (true) {
        const st = r.statusOf(i) orelse return error.TestUnexpectedResult;
        if (st.phase == .ready and st.tools_known and !st.tools_pending) break;
        if (io_mod.milliTimestamp() > deadline) return error.Timeout;
        if (try r.engine.next(100)) |e| try r.onEvent(e);
    }
    try r.publish();
}

/// Test only: the saved tool names folder under `home`, owned by `testing.allocator`.
fn toolNamesDirForTest(home: []const u8) ![]u8 {
    return std.Io.Dir.path.join(testing.allocator, &.{ home, "mcp-tools" });
}

fn savedNamesExist(dir: []const u8, key: saved_tool_names.Key) !bool {
    const names = (try saved_tool_names.read(testing.allocator, dir, key)) orelse return false;
    saved_tool_names.freeNames(testing.allocator, names);
    return true;
}

test "a login that ends keeps the list the server still holds off disk" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try toolNamesDirForTest(f.home);
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, options, false);
    defer r.deinit();
    const key = r.servers()[0].list_key.?;
    try r.engine.needTools("fake");
    try ownerStepsUntilListed(&r, 0);
    r.keepToolNames();
    try testing.expect(try savedNamesExist(dir, key));

    // What a logout does: the names go, and the login flags start over, while the engine still holds the list it
    // got for the login that ended.
    r.forgetToolNames(0);
    r.setLoginFlags(0, .{});
    r.keepToolNames();
    try testing.expect(!try savedNamesExist(dir, key));
}

test "a login that another fx logged out of takes the tool names fx kept with it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try toolNamesDirForTest(f.home);
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, options, false);
    defer r.deinit();
    const key = r.servers()[0].list_key.?;
    try saved_tool_names.write(testing.allocator, dir, key, &.{"search"});
    r.flags[0] = .{ .signed_in = true, .tried = @splat(7) };

    try r.signOutAfterLoginGone(0);
    try testing.expect(!try savedNamesExist(dir, key));
}

test "a login the server drops takes the tool names fx kept with it, and a request for more scopes keeps them" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try toolNamesDirForTest(f.home);
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, options, false);
    defer r.deinit();
    const key = r.servers()[0].list_key.?;
    try saved_tool_names.write(testing.allocator, dir, key, &.{"search"});
    r.flags[0] = .{ .signed_in = true };

    try r.onServer(0, "web", .{ .auth_required = .{ .step_up = true } });
    try testing.expect(try savedNamesExist(dir, key));
    try r.onServer(0, "web", .{ .auth_required = .{ .step_up = false, .refused = .{ .status = 400, .code = "invalid_grant" } } });
    try testing.expect(!try savedNamesExist(dir, key));
}

test "a logout that can't read the saved logins keeps the tool names fx kept, as it keeps the login" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try toolNamesDirForTest(f.home);
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const url = "https://web.example.invalid/mcp";
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, .{ .name = "web", .url = url }, "{\"access\":\"w1\"}");
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = url }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    const key = r.servers()[0].list_key.?;
    try saved_tool_names.write(testing.allocator, dir, key, &.{"search"});
    // Others can read the store's file now, so fx refuses to read it.
    var folder = try f.tmp.dir.openDir(testing.io, ".fx/mcp-credentials", .{ .iterate = true });
    defer folder.close(testing.io);
    var files = folder.iterate();
    while (try files.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        var file = try folder.openFile(testing.io, entry.name, .{ .mode = .read_write });
        defer file.close(testing.io);
        try file.setPermissions(testing.io, .fromMode(0o644));
    }

    try testing.expectError(error.CredentialStoreUnreadable, r.logout("web", .hold, null));
    try testing.expect(try savedNamesExist(dir, key));
}

test "the tool names of a list are on disk when the request that waited for the list returns" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try toolNamesDirForTest(f.home);
    defer testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A program that exits once it has the list, as `fx mcp show` does, finds its names kept.
    _ = (try r.tools(arena.allocator(), "fake", null)).tools;
    try testing.expect(try savedNamesExist(dir, r.servers()[0].list_key.?));
}

/// The record of the sign-outs kept under `home` by a file store, or null
/// when none was kept. `alloc` owns the text.
fn keptSignOutsRecord(alloc: Allocator, home: []const u8) !?[]u8 {
    const path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp-revocations.json" });
    defer alloc.free(path);
    var file = std.Io.Dir.openFileAbsolute(testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(testing.io);
    return try io_mod.readFileToEnd(alloc, &file, 1 << 20);
}

fn queuedRequests(r: *Runtime) usize {
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    return r.queue.items.len;
}

test "a logout cancelled while it is still queued ends with Cancelled and changes nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const url = "https://web.example.invalid/mcp";
    const key: credentials.Key = .{ .name = "web", .url = url };
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, key, "{\"access\":\"w1\"}");
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = url }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();

    // fx's owner takes requests in the order they came, and never holds a
    // logout, so this owner plays its part: it leaves the logout queued and
    // handles only the cancel its caller sends, the branch a cancel takes for
    // a logout that has not run.
    const QueueOwner = struct {
        /// Far past the two posts, which come at once, so a logout that
        /// ends without posting fails the test instead of hanging it.
        const queued_wait_ms: i64 = 10_000;

        fn run(runtime: *Runtime, failed: *?anyerror) void {
            const deadline_ms = runtime.nowMs() + queued_wait_ms;
            // Each `post` wakes the engine's wait.
            while (queuedRequests(runtime) < 2) {
                if (runtime.nowMs() >= deadline_ms) {
                    failed.* = error.TestLogoutNeverQueued;
                    return;
                }
                _ = runtime.engine.next(idle_wait_ms) catch |err| {
                    failed.* = err;
                };
            }
            runtime.mutex.lockUncancelable(runtime.io);
            const cancel = runtime.queue.orderedRemove(1);
            runtime.mutex.unlock(runtime.io);
            runtime.handle(cancel) catch |err| {
                failed.* = err;
            };
            runtime.flush();
        }
    };
    var failed: ?anyerror = null;
    var cancel: std.atomic.Value(bool) = .init(true);
    const queue_owner = try std.Thread.spawn(.{}, QueueOwner.run, .{ &r, &failed });
    const got = r.logout("web", .hold, &cancel);
    queue_owner.join();
    try testing.expectEqual(@as(?anyerror, null), failed);
    try testing.expectError(error.Cancelled, got);
    try testing.expectEqual(@as(usize, 0), queuedRequests(&r));

    // Nothing changed: the saved login stays as it was, and no sign-out was kept.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"access\":\"w1\"}", (try store.lookup(a, key)).?);
    try testing.expectEqual(@as(?[]u8, null), try keptSignOutsRecord(a, f.home));
}

test "keeping the held sign-out gives back no block that still holds its credential" {
    const needle = "SECRET_MARK_mcp_held_sign_out";
    // The access token comes first and the long refresh token after it, so the writer grows after it holds the needle.
    const padding: [3000]u8 = @splat('x');
    const login = "{\"access\":\"" ++ needle ++ "\",\"refresh\":\"" ++ padding ++ "\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://a.example.invalid/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"https://a.example.invalid/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" }};
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, .{ .name = "a", .url = "https://a.example.invalid/mcp" }, login);
    try testing.expect(try r.pickUpLogin(0));

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    const gpa = r.gpa;
    r.gpa = scan.allocator();
    defer r.gpa = gpa;
    // No revocation endpoint, so nothing is kept: only the writer and the decode run.
    try testing.expect(try r.keepHeldSignOut(0) == null);
    try scan.expectWiped();
}

test "keeping a sign-out gives back no block of its decode that still holds a token" {
    const needle = "SECRET_MARK_mcp_kept_sign_out";
    // `\u0053` is `S`: an escaped token is decoded into the arena, and a plain one is not.
    const saved = "{\"access\":\"\\u0053" ++ needle[1..] ++ "\",\"refresh\":\"\\u0053" ++ needle[1..] ++ "_refresh\",\"revocation_endpoint\":null,\"client_id\":\"c1\",\"client_secret\":\"\\u0053" ++ needle[1..] ++ "_client\",\"method\":\"none\"}";
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "a", .transport = .http, .url = "https://a.example.invalid/mcp" }};
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    const gpa = r.gpa;
    r.gpa = scan.allocator();
    defer r.gpa = gpa;
    try testing.expect(r.keepSignOut(saved, "https://a.example.invalid/mcp") == null);
    try scan.expectWiped();
}

test "a logout whose revocation wait is cancelled stays signed out, and its revocation stays kept to send again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // An authorization server that takes the revocation's connection and never answers.
    const any_port = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var silent = try any_port.listen(testing.io, .{});
    var silent_open = true;
    defer if (silent_open) silent.deinit(testing.io);
    const port = silent.socket.address.getPort();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try a.print("http://127.0.0.1:{d}/mcp", .{port});
    const credential = try a.print(
        "{{\"access\":\"at-held\",\"refresh\":\"rt-held\",\"expires_at_ms\":null,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"revocation_endpoint\":\"http://127.0.0.1:{d}/revoke\",\"resource\":\"{s}\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}",
        .{ port, port, url },
    );
    const key: credentials.Key = .{ .name = "web", .url = url };
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, key, credential);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = url }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    try testing.expect((try r.statuses(a))[0].signed_in);

    // Set before the logout starts: its caller sends the cancel at its first
    // look, after the owner, which takes requests in order, has signed out
    // and sent the revocation.
    var cancel: std.atomic.Value(bool) = .init(true);
    const started_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    const done = try r.logout("web", .hold, &cancel);
    const waited_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds() - started_ms;
    // The cancel ended the wait, not the revocation's deadline.
    try testing.expect(waited_ms < revoke_wait_ms);
    try testing.expectEqual(Logout.Revocation.unconfirmed, done.revocation);
    try testing.expect(done.retry_later);
    try testing.expectEqual(@as(?anyerror, null), done.kept);

    // Signed out here and in the store.
    try testing.expect(!(try r.statuses(a))[0].signed_in);
    try testing.expectEqual(@as(?[]u8, null), try store.lookup(a, key));
    // The revocation stays kept, with the refresh token it sent.
    const kept = (try keptSignOutsRecord(a, f.home)) orelse return error.TestExpectedKeptSignOut;
    try testing.expect(std.mem.find(u8, kept, "\"rt-held\"") != null);

    // Closing resets the connection the revocation still holds, so the
    // runtime's end does not wait for it.
    silent.deinit(testing.io);
    silent_open = false;
}

test "a logout's revocation is confirmed by a 2xx, refused once nothing sends it, and unanswered while it is on its way" {
    try testing.expectEqual(kept_sign_outs.SentEnd.confirmed, Runtime.sentEnd(204, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.confirmed, Runtime.sentEnd(200, true));
    try testing.expectEqual(kept_sign_outs.SentEnd.refused, Runtime.sentEnd(503, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.refused, Runtime.sentEnd(null, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.unanswered, Runtime.sentEnd(null, true));
    try testing.expectEqual(kept_sign_outs.SentEnd.unanswered, Runtime.sentEnd(503, true));
}

test "a held call's URLs are opened only when the user accepted every one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"},\"b\":{\"action\":\"accept\"}}", 2) == .accepted);
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"},\"b\":{\"action\":\"decline\"}}", 2) == .declined);
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"cancel\"},\"b\":{\"action\":\"accept\"}}", 2) == .cancelled);
    // A URL with no answer, or no answer at all, is not consent.
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"}}", 2) == .cancelled);
    try testing.expect(urlChoice(a, null, 1) == .cancelled);
    try testing.expect(urlChoice(a, "not json", 1) == .cancelled);
}

test "answers go back under the server's keys, and an answer that can't be read declines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const keys = [_][]const u8{ "\"confirm\"", "\"pick\"" };
    const values = inputValues(a, "{\"pick\":{\"action\":\"decline\"},\"confirm\":{\"action\":\"accept\",\"content\":{\"ok\":true}}}", &keys).?;
    try testing.expectEqualStrings("{\"action\":\"accept\",\"content\":{\"ok\":true}}", values[0]);
    try testing.expectEqualStrings("{\"action\":\"decline\"}", values[1]);
    try testing.expect(inputValues(a, "{\"confirm\":{\"action\":\"accept\"}}", &keys) == null);
    try testing.expect(inputValues(a, "[]", &keys) == null);

    const accepted = elicitAnswer(a, "{\"elicitation\":{\"action\":\"accept\",\"content\":{\"choice\":\"x\"}}}").?;
    try testing.expectEqual(.accept, accepted.action);
    try testing.expectEqualStrings("{\"choice\":\"x\"}", accepted.content.?);
    const declined = elicitAnswer(a, "{\"elicitation\":{\"action\":\"decline\"}}").?;
    try testing.expectEqual(.decline, declined.action);
    try testing.expect(declined.content == null);
    try testing.expect(elicitAnswer(a, "{\"elicitation\":{\"action\":\"maybe\"}}") == null);
    try testing.expect(elicitAnswer(a, "{}") == null);
    try testing.expect(elicitAnswer(a, null) == null);

    try testing.expectEqualStrings("{}", declaredCapabilities(.{}));
    try testing.expectEqualStrings("{\"elicitation\":{\"form\":{}}}", declaredCapabilities(.{ .form = true }));
    try testing.expectEqualStrings("{\"elicitation\":{\"form\":{},\"url\":{}}}", declaredCapabilities(.{ .form = true, .url = true }));
}

test "a round's answers are found by each key however its name is spelled, and given back as written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The round's keys as the server wrote them: an escape, a non-ASCII character with an astral pair, a quote, a
    // backslash and a slash.
    const keys = [_][]const u8{ "\"\\u0061b\"", "\"caf\\u00e9 \\ud83d\\ude00 é\"", "\"q\\\"u\\\\o\\/te\"" };
    // The answer spells each name another way, in another order. Its values keep their own bytes, spaces included.
    const json =
        \\{ "q\"u\\o/te" : {"action":"cancel"} , "café 😀 é":{ "action":"accept","content":{"n": 1.50}},"ab":{"action":"decline"}}
    ;
    const values = inputValues(a, json, &keys).?;
    try testing.expectEqualStrings("{\"action\":\"decline\"}", values[0]);
    try testing.expectEqualStrings("{ \"action\":\"accept\",\"content\":{\"n\": 1.50}}", values[1]);
    try testing.expectEqualStrings("{\"action\":\"cancel\"}", values[2]);

    // A name that only starts like a key, a key left out, a repeat standing for another key, and text after the
    // answers are each an answer that can't be read.
    try testing.expect(inputValues(a, "{\"abc\":{},\"x\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{},\"a\\u0062\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{}} {}", &.{"\"ab\""}) == null);
    try testing.expect(inputValues(a, "{\"ab\":", &.{"\"ab\""}) == null);
}

/// What `inputValues` did before it read the answers' slices: every key decoded through std.json and the answers
/// parsed into a tree and written out again. It is the oracle of the test below.
fn inputValuesByDecoding(a: Allocator, json: []const u8, keys: []const []const u8) ?[]const []const u8 {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .parse_numbers = false }) catch return null;
    if (answers != .object) return null;
    const values = a.alloc([]const u8, keys.len) catch return null;
    for (keys, values) |token, *value| {
        const key = json_decode.parseFromSliceLeaky([]const u8, a, token, .{}) catch return null;
        const answer = answers.object.get(key) orelse return null;
        value.* = std.json.Stringify.valueAlloc(a, answer, .{}) catch return null;
    }
    return values;
}

test "a round's answers are the ones std.json finds by each decoded key, on hostile keys and answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const key_sets = [_][]const []const u8{
        &.{"\"k\""},
        &.{ "\"\\u0061b\"", "\"ab2\"" },
        &.{ "\"caf\\u00e9 \\ud83d\\ude00\"", "\"\\u00e9\"", "\"e\"" },
        &.{ "\"q\\\"u\\\\o\\/te\"", "\"a\\u0000b\"" },
        &.{ "\"\\u0131\"", "\"i\"" },
        &.{"\"\\ud800\""},
        &.{"\"\""},
    };
    const answer_texts = [_][]const u8{
        "{\"k\":{\"action\":\"accept\"}}",
        "{ \"k\" : { \"action\" : \"decline\" } }",
        "{\"ab\":{\"action\":\"accept\",\"content\":{\"n\":1.50}},\"ab2\":{\"action\":\"cancel\"}}",
        "{\"a\\u0062\":{\"action\":\"accept\"},\"ab2\":{}}",
        "{\"café 😀\":{\"action\":\"accept\"},\"é\":{\"action\":\"decline\"},\"e\":{\"action\":\"cancel\"}}",
        "{\"caf\\u00e9 \\ud83d\\ude00\":{},\"\\u00e9\":{},\"e\":{}}",
        "{\"q\\\"u\\\\o/te\":{\"action\":\"accept\"},\"a\\u0000b\":{\"action\":\"accept\"}}",
        "{\"\\u0131\":{\"action\":\"accept\"},\"i\":{\"action\":\"decline\"}}",
        "{\"\":{\"action\":\"accept\"}}",
        "{\"k\":{\"action\":\"accept\"},\"extra\":[1,2,{\"x\":null}]}",
        "{\"k\":1e400}",
        "{\"k\":",
        "{\"k\":{}} tail",
        "[]",
        "\"k\"",
        "",
    };
    for (key_sets) |keys| for (answer_texts) |text| {
        const raw = inputValues(a, text, keys);
        const decoded = inputValuesByDecoding(a, text, keys);
        try testing.expectEqual(decoded == null, raw == null);
        const found = raw orelse continue;
        for (found, decoded.?) |slice, canonical| {
            // The slice is the answer as written; read as JSON it is the value the decoding path wrote out.
            const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, slice, .{ .parse_numbers = false });
            try testing.expectEqualStrings(canonical, try std.json.Stringify.valueAlloc(a, tree, .{}));
        }
    };
}

test "a round's requests are kept as the engine read them, and freed with the question" {
    const engine_requests = [_]mcp.mrtr.Request{
        .{ .key = "\"\\u0061b\"", .kind = .elicitation, .raw = "{\"method\":\"elicitation/create\",\"params\":{ \"message\":\"m\" }}", .params = "{ \"message\":\"m\" }" },
        .{ .key = "\"caf\\u00e9 😀\"", .kind = .roots, .raw = "{\"method\":\"roots/list\"}", .params = null },
        .{ .key = "\"s\"", .kind = .sampling, .raw = "{\"method\":\"sampling/createMessage\",\"params\":{}}", .params = "{}" },
    };
    const kept = try keepRequests(testing.allocator, &engine_requests);
    defer kept.free(testing.allocator);
    try testing.expectEqual(engine_requests.len, kept.requests.len);
    for (engine_requests, kept.requests) |engine_request, request| {
        try testing.expectEqualStrings(engine_request.key, request.key);
        try testing.expectEqualStrings(engine_request.raw, request.raw);
        try testing.expect(request.key.ptr != engine_request.key.ptr);
        try testing.expectEqual(engine_request.params == null, request.params == null);
        if (engine_request.params) |params| try testing.expectEqualStrings(params, request.params.?);
    }
    try testing.expectEqual(core_mrtr.RawRequest.Kind.elicitation, kept.requests[0].kind);
    try testing.expectEqual(core_mrtr.RawRequest.Kind.roots, kept.requests[1].kind);
    try testing.expectEqual(core_mrtr.RawRequest.Kind.sampling, kept.requests[2].kind);
    const none = try keepRequests(testing.allocator, &.{});
    none.free(testing.allocator);
}

test "keeping a round's requests releases memory when an allocation fails" {
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, keepAllocationFailures, .{});
}

fn keepAllocationFailures(gpa: Allocator) !void {
    const requests = [_]mcp.mrtr.Request{
        .{ .key = "\"k\"", .kind = .elicitation, .raw = "{\"method\":\"elicitation/create\",\"params\":{}}", .params = "{}" },
        .{ .key = "\"r\"", .kind = .roots, .raw = "{\"method\":\"roots/list\"}", .params = null },
    };
    const kept = try keepRequests(gpa, &requests);
    kept.free(gpa);
}

/// What the engine gives the host when a call ends with a protocol error.
fn failedCall(code: i64, message: []const u8, data: ?[]const u8) struct { answer: ?mcp.tools.Call, outcome: engine.Outcome, maybe_ran: bool, timed_out: bool } {
    return .{
        .answer = .{ .failure = .{ .code = code, .message = message, .data = data } },
        .outcome = .failure,
        .maybe_ran = false,
        .timed_out = false,
    };
}

/// The host's copy of a failure; `testing.allocator` is the scratch, so a leak in it fails the test.
fn keptFailure(a: Allocator, code: i64, data: ?[]const u8) !CallResult {
    return copyCall(testing.allocator, a, failedCall(code, "\"m\"", data));
}

/// What the host reads of `raw`, as the spec says: the data as `std.json` writes it with no spaces,
/// or null when the data is nested past the limit or is not JSON. The text is in `a`.
fn compactOf(a: Allocator, raw: []const u8) ?[]const u8 {
    if (json_depth.exceedsDepth(raw, data_depth_max)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return null;
    return std.json.Stringify.valueAlloc(a, value, .{}) catch null;
}

const cut_marker = " ... [data truncated";

/// The bound the model sees, checked on a cut: `held` is one JSON string literal
/// whose quotes and escaped prefix take at most `data_cap` bytes, then a marker of at most
/// `data_marker_max` bytes that names the length of the text it was cut from; the prefix is a
/// prefix of that text that ends where a character ends and is the longest that fits; and that
/// text did not fit whole. The text is `raw` when it is longer than `data_parse_max`, and
/// otherwise the data as the host reads it, `std.json`'s compact writing of it.
fn expectBoundedCut(a: Allocator, raw: []const u8, held: []const u8) !void {
    const source: []const u8 = if (raw.len > data_parse_max) raw else compactOf(a, raw) orelse return error.TestUnexpectedResult;
    try expectCutOf(a, source, held);
}

/// `expectBoundedCut` for a `source` the caller worked out.
fn expectCutOf(a: Allocator, source: []const u8, held: []const u8) !void {
    try testing.expect(source.len > data_cap);
    try testing.expect(std.unicode.utf8ValidateSlice(held));
    const decoded = try json_decode.parseFromSliceLeaky([]const u8, a, held, .{});
    try testing.expect(std.unicode.utf8ValidateSlice(decoded));
    const at = std.mem.find(u8, decoded, cut_marker) orelse return error.TestUnexpectedResult;
    const marker = try a.print("{s}", .{decoded[at..]});
    try testing.expect(marker.len <= data_marker_max);
    try testing.expectEqualStrings(try a.print(" ... [data truncated: {d} bytes, cap is {d}]", .{ source.len, data_cap }), marker);
    // The marker has no escapes, so it is the end of `held` before its closing quote.
    const before = held.len - marker.len;
    try testing.expect(before <= data_cap);
    const prefix = decoded[0..at];
    try testing.expectEqualStrings(source[0..prefix.len], prefix);
    // The longest prefix that fits: the next character would not.
    if (prefix.len < source.len) {
        const width = @min(std.unicode.utf8ByteSequenceLength(source[prefix.len]) catch 1, source.len - prefix.len);
        try testing.expect(before + escapedCost(source[prefix.len..][0..width]) > data_cap);
    }
}

test "copyCall keeps a protocol error's data as compact JSON, whatever its code" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "{\"errors\":[{\"path\":[\"limit\"]}]}";
    try testing.expectEqualStrings(data, (try keptFailure(a, -32602, data)).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("\"why\"", (try keptFailure(a, -32603, "\"why\"")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("42", (try keptFailure(a, -32000, "42")).failure.data orelse "(dropped)");
    // The host writes the text the model sees, so what core reads back is the same text.
    try testing.expectEqualStrings("{\"a\":[1,2]}", (try keptFailure(a, -32602, "{ \"a\" : [ 1 , 2 ] }")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("{\"errors\":[{\"path\":[\"limit\"]}]}", (try keptFailure(a, -32602, "{  \"errors\" : [   { \"path\" : [ \"limit\" ] }   ]  }")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("\"\u{e9}/\"", (try keptFailure(a, -32602, "\"\\u00e9\\/\"")).failure.data orelse "(dropped)");
}

test "copyCall keeps nothing for an error without data or with null data, and its code and message as they were" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, null)).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "null")).failure.data);
    const kept = try keptFailure(a, -32602, "{\"errors\":[]}");
    try testing.expectEqual(@as(i64, -32602), kept.failure.code);
    try testing.expectEqualStrings("\"m\"", kept.failure.message);
}

test "copyCall holds data whose compact text is exactly the cap whole, and cuts one byte more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fit = try a.alloc(u8, data_cap);
    @memset(fit, 'x');
    fit[0] = '"';
    fit[data_cap - 1] = '"';
    try testing.expectEqualStrings(fit, (try keptFailure(a, -32602, fit)).failure.data orelse "(dropped)");
    const over = try a.alloc(u8, data_cap + 1);
    @memset(over, 'x');
    over[0] = '"';
    over[data_cap] = '"';
    try expectBoundedCut(a, over, (try keptFailure(a, -32602, over)).failure.data orelse return error.TestUnexpectedResult);
}

test "copyCall counts escapes against the cap: quotes and backslashes cost two bytes, control bytes six" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A JSON string full of escaped quotes: 10,002 bytes, so it is cut from its own text.
    const quotes = try a.alloc(u8, 2 + 2 * 5000);
    quotes[0] = '"';
    quotes[quotes.len - 1] = '"';
    for (0..5000) |i| {
        quotes[1 + 2 * i] = '\\';
        quotes[2 + 2 * i] = '"';
    }
    const cut = (try keptFailure(a, -32602, quotes)).failure.data orelse return error.TestUnexpectedResult;
    try expectBoundedCut(a, quotes, cut);
    // Every byte of that prefix costs two: it ends exactly at the cap after escaping.
    const decoded = try json_decode.parseFromSliceLeaky([]const u8, a, cut, .{});
    const at = std.mem.find(u8, decoded, cut_marker).?;
    try testing.expectEqual(@as(usize, data_cap - 2), 2 * at);
    // A JSON string of control characters is written with `\u0007`: a backslash costs two, the rest one.
    const bell_text = try a.alloc(u8, 2000);
    @memset(bell_text, 0x07);
    const bells = try std.json.Stringify.valueAlloc(a, bell_text, .{});
    try expectBoundedCut(a, bells, (try keptFailure(a, -32602, bells)).failure.data orelse return error.TestUnexpectedResult);
    // Bytes that no JSON holds are cut without being read when they are long, at the cost of each.
    const raw_bells = try a.alloc(u8, 20000);
    @memset(raw_bells, 0x07);
    try expectBoundedCut(a, raw_bells, (try keptFailure(a, -32602, raw_bells)).failure.data orelse return error.TestUnexpectedResult);
    const mixed = try a.alloc(u8, 20000);
    for (mixed, 0..) |*byte, i| byte.* = "\"\\\x07\n\ta"[i % 6];
    try expectBoundedCut(a, mixed, (try keptFailure(a, -32602, mixed)).failure.data orelse return error.TestUnexpectedResult);
    // The cost of each ASCII byte is what `std.json` writes for it.
    var written: std.Io.Writer.Allocating = .init(a);
    for (0..0x80) |byte| {
        written.clearRetainingCapacity();
        try std.json.Stringify.encodeJsonStringChars(&.{@as(u8, @intCast(byte))}, .{}, &written.writer);
        try testing.expectEqual(written.writer.buffered().len, escapedCost(&.{@as(u8, @intCast(byte))}));
    }
}

test "copyCall cuts data that compacts to more than the cap even when its own text is shorter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `1e-300` is 6 bytes and `std.json` writes it as 302: core's round trip would grow this past
    // its own metadata limit, so the host cuts what the model would see, the compact text.
    const floats = try a.alloc(u8, 7 * 1000);
    for (0..1000) |i| @memcpy(floats[7 * i ..][0..7], "1e-300,");
    floats[floats.len - 1] = ']';
    const raw = try a.print("[{s}", .{floats});
    try testing.expect(raw.len < data_cap);
    try expectBoundedCut(a, raw, (try keptFailure(a, -32602, raw)).failure.data orelse return error.TestUnexpectedResult);
}

/// Counts the bytes an allocator holds at once, to see what a call keeps in its scratch.
const PeakAllocator = struct {
    backing: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const out = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return out;
    }

    // Never grows or shrinks in place, so the peak does not depend on what the backing allocator can do.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.live -= memory.len;
        self.backing.rawFree(memory, alignment, return_address);
    }
};

/// `[5e-324,` and so on to 16,383 bytes: each number is 6 bytes that `std.json` writes as 327.
fn tinyNumbers(a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (0..2340) |_| try out.appendSlice(a, "5e-324,");
    try out.appendSlice(a, "0]");
    return out.items;
}

fn nestedArrays(a: Allocator, depth: usize) ![]const u8 {
    const text = try a.alloc(u8, depth * 2);
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

test "copyCall gives the model what it gave for the hostile data a review sent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 16 KiB of `5e-324` writes as 765,183 bytes: the model gets the cap and a marker that names that length.
    const tiny = try tinyNumbers(a);
    try testing.expectEqual(@as(usize, 16383), tiny.len);
    const tiny_kept = (try keptFailure(a, -32602, tiny)).failure.data orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 8240), tiny_kept.len);
    try testing.expect(std.mem.find(u8, tiny_kept, " ... [data truncated: 765183 bytes, cap is 8192]\"") != null);
    try expectBoundedCut(a, tiny, tiny_kept);
    // 10,000 levels in 20 KB: too long to read, so it is cut as a string of its own text.
    const deep = try nestedArrays(a, 10_000);
    const deep_kept = (try keptFailure(a, -32602, deep)).failure.data orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 8239), deep_kept.len);
    try expectBoundedCut(a, deep, deep_kept);
    // 128 levels are kept as they are, and 129 are left out.
    const at_limit = try nestedArrays(a, 128);
    try testing.expectEqualStrings(at_limit, (try keptFailure(a, -32602, at_limit)).failure.data orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, try nestedArrays(a, 129))).failure.data);
}

test "copyCall never holds more than the cap of the compact text, even for the moment of the cut" {
    var out: std.heap.ArenaAllocator = .init(testing.allocator);
    defer out.deinit();
    const tiny = try tinyNumbers(out.allocator());
    // What the parse alone takes of scratch.
    var tree: PeakAllocator = .{ .backing = testing.allocator };
    {
        var arena: std.heap.ArenaAllocator = .init(tree.allocator());
        defer arena.deinit();
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), tiny, .{});
    }
    var scratch: PeakAllocator = .{ .backing = testing.allocator };
    const kept = (try boundErrorData(scratch.allocator(), out.allocator(), tiny)).?;
    try expectBoundedCut(out.allocator(), tiny, kept);
    // Empty again on return, and at its fullest the parse tree and at most two caps of text: the compact
    // text is 765,183 bytes, which nothing holds.
    try testing.expectEqual(@as(usize, 0), scratch.live);
    try testing.expect(scratch.peak <= tree.peak + 2 * data_cap);
}

test "copyCall never holds a huge error data whole, and cuts it where a character ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    huge[0] = '"';
    huge[huge.len - 1] = '"';
    const before = arena.queryCapacity();
    const cut = (try keptFailure(a, -32602, huge)).failure.data orelse return error.TestUnexpectedResult;
    try expectBoundedCut(a, huge, cut);
    try testing.expect(arena.queryCapacity() - before < 64 * 1024);
    // Characters of two, three and four bytes across the cap, at every shift.
    const letters = [_][]const u8{ "\u{e9}", "\u{20ac}", "\u{1f600}" };
    for (letters) |letter| {
        for (0..letter.len) |shift| {
            const wide = try a.alloc(u8, 3 * data_cap);
            wide[0] = '"';
            var at: usize = 1;
            for (0..shift) |_| {
                wide[at] = 'a';
                at += 1;
            }
            while (at + letter.len < wide.len) : (at += letter.len) @memcpy(wide[at..][0..letter.len], letter);
            while (at < wide.len - 1) : (at += 1) wide[at] = 'a';
            wide[wide.len - 1] = '"';
            try expectBoundedCut(a, wide, (try keptFailure(a, -32602, wide)).failure.data orelse return error.TestUnexpectedResult);
        }
    }
}

test "copyCall leaves out data it cannot read safely: not UTF-8, not JSON, or nested past the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.alloc(u8, 20000);
    @memset(bytes, 0xff);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, bytes)).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, bytes[0..100])).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "{\"a\":")).failure.data);
    // At the limit the data is kept whole. One level past it, and at the 1,900 the engine reads, it is left
    // out, since core writing it again would run out of `std.json`'s 256 levels of nesting.
    for ([_]usize{ data_depth_max, data_depth_max + 1, 300, 1900 }) |depth| {
        const nested = try a.alloc(u8, depth * 2);
        @memset(nested[0..depth], '[');
        @memset(nested[depth..], ']');
        const kept = (try keptFailure(a, -32602, nested)).failure.data;
        if (depth <= data_depth_max) {
            try testing.expectEqualStrings(nested, kept orelse "(dropped)");
        } else {
            try testing.expectEqual(@as(?[]const u8, null), kept);
        }
    }
    // Brackets inside a string are not nesting.
    const brackets = try a.alloc(u8, 2 + 400);
    @memset(brackets, '[');
    brackets[0] = '"';
    brackets[brackets.len - 1] = '"';
    try testing.expectEqualStrings(brackets, (try keptFailure(a, -32602, brackets)).failure.data orelse "(dropped)");
}

test "copyCall writes numbers as std.json does, as core's own round trip would, and leaves out a repeated key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("0.1", (try keptFailure(a, -32602, "0.1000000000000000055511151231257827")).failure.data orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("12345678901234567000", (try keptFailure(a, -32602, "12345678901234567890.5")).failure.data orelse return error.TestUnexpectedResult);
    // Valid JSON, but `std.json` refuses a key it already has, so the data cannot be read.
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "{\"a\":1,\"a\":2}")).failure.data);
}

test "copyCall leaves out the data of a -32042 answer: the URLs it lists are the host's to ask about" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const urls = "{\"elicitations\":[{\"mode\":\"url\",\"elicitationId\":\"e1\",\"url\":\"https://example.test/authorize\",\"message\":\"Sign in\"}]}";
    const kept = try keptFailure(a, -32042, urls);
    try testing.expectEqual(@as(i64, -32042), kept.failure.code);
    try testing.expectEqual(@as(?[]const u8, null), kept.failure.data);
}

test "copyCall keeps a successful result and an ended call as they were" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try copyCall(testing.allocator, a, .{
        .answer = @as(?mcp.tools.Call, .{ .result = .{ .content = "[]", .structured = null, .is_error = true } }),
        .outcome = engine.Outcome.result,
        .maybe_ran = false,
        .timed_out = false,
    });
    try testing.expectEqualStrings("[]", ok.result.content);
    try testing.expect(ok.result.is_error);
    const lost = try copyCall(testing.allocator, a, .{
        .answer = @as(?mcp.tools.Call, null),
        .outcome = engine.Outcome.lost,
        .maybe_ran = true,
        .timed_out = false,
    });
    try testing.expectEqual(engine.Outcome.lost, lost.ended.outcome);
}

test "a lost call's trace line names the server, transport, reason, protocol, status, and restart, and nothing else" {
    var buf: [lost_call_line_max_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        "MCP call lost server=web transport=http why=stream_broken protocol=2026-07-28 status=0 restarted=false",
        lostCallLine(&buf, "web", "http", "stream_broken", "2026-07-28", 0, false),
    );
    try testing.expectEqualStrings(
        "MCP call lost server=web transport=http why=resume_refused protocol=2025-11-25 status=503 restarted=false",
        lostCallLine(&buf, "web", "http", "resume_refused", "2025-11-25", 503, false),
    );
    try testing.expectEqualStrings(
        "MCP call lost server=local transport=stdio why=link_down protocol=none status=0 restarted=true",
        lostCallLine(&buf, "local", "stdio", "link_down", null, 0, true),
    );
}

test "many failing calls with a huge error data each stay bounded" {
    // A server that answers every call with 300 KB of data must cost the host the
    // cap for each call and no more, and every call still gets its data.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try testing.allocator.alloc(u8, 300 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    huge[0] = '"';
    huge[huge.len - 1] = '"';
    const calls = 200;
    const before = arena.queryCapacity();
    for (0..calls) |_| {
        const cut = (try keptFailure(a, -32602, huge)).failure.data orelse return error.TestUnexpectedResult;
        try testing.expect(cut.len <= data_cap + data_marker_max);
    }
    // Each call holds its cut and the allocator's slack, and nothing of the parse.
    try testing.expect(arena.queryCapacity() - before < calls * (2 * data_cap));
}

/// Reads the fuzzer's bytes one choice at a time; past the end it reads zeros.
const ErrorDataScript = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(s: *ErrorDataScript) u8 {
        if (s.at >= s.bytes.len) return 0;
        defer s.at += 1;
        return s.bytes[s.at];
    }
};

/// The whitespace JSON allows between tokens, as one byte of the script picks it. The first is none.
const json_gaps = [_][]const u8{ "", " ", "\t", "\n", "\r", " \r\n\t" };

/// One gap of whitespace, picked by the next byte of the script.
fn appendGap(a: Allocator, out: *std.ArrayList(u8), script: *ErrorDataScript) !void {
    try out.appendSlice(a, json_gaps[script.next() % json_gaps.len]);
}

/// What `second` adds after the first value: a gap, `,`, a gap, then, for an object, the member's name `"a"`, a gap,
/// `:` and a gap, and then the value `0`. The script picks the gaps in that order.
fn appendSecondValue(a: Allocator, out: *std.ArrayList(u8), script: *ErrorDataScript, object: bool) !void {
    try appendGap(a, out, script);
    try out.append(a, ',');
    try appendGap(a, out, script);
    if (object) {
        try out.appendSlice(a, "\"a\"");
        try appendGap(a, out, script);
        try out.append(a, ':');
        try appendGap(a, out, script);
    }
    try out.append(a, '0');
}

/// `string`, a JSON string literal, as the one value of a JSON text of shape 2 (the string alone), 3 (an object) or
/// 4 (an array), with insignificant whitespace in every place JSON allows it: around the text, after the brackets,
/// around `:` and `,`. With `second` the object and the array hold one more value, so a `,` is written. The strings keep
/// their own spaces. The script picks each gap in the order the text is written.
fn spacedErrorData(a: Allocator, script: *ErrorDataScript, shape: u8, string: []const u8, second: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendGap(a, &out, script);
    switch (shape) {
        2 => try out.appendSlice(a, string),
        3 => {
            try out.append(a, '{');
            try appendGap(a, &out, script);
            try out.appendSlice(a, "\"detail\"");
            try appendGap(a, &out, script);
            try out.append(a, ':');
            try appendGap(a, &out, script);
            try out.appendSlice(a, string);
            if (second) try appendSecondValue(a, &out, script, true);
            try appendGap(a, &out, script);
            try out.append(a, '}');
        },
        else => {
            try out.append(a, '[');
            try appendGap(a, &out, script);
            try out.appendSlice(a, string);
            if (second) try appendSecondValue(a, &out, script, false);
            try appendGap(a, &out, script);
            try out.append(a, ']');
        },
    }
    try appendGap(a, &out, script);
    return out.items;
}

/// The most bytes of an input that `fuzzErrorData` reads. A saved input past it
/// reads as empty.
const mcp_error_data_buffer_bytes = 64;

fn fuzzErrorData(_: void, smith: *testing.Smith) !void {
    var buffer: [mcp_error_data_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var script: ErrorDataScript = .{ .bytes = buffer[0..len] };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const code: i64 = switch (script.next() % 3) {
        0 => -32602,
        1 => -32603,
        else => -32042,
    };
    const shape = script.next() % 6;
    const mode = script.next() % 4;
    // Shapes 2 to 4 are valid JSON around one string, with whitespace between its tokens (see `spacedErrorData`);
    // shape 5 is bytes of one class, which no JSON holds.
    // A valid string is made of letters, or of one class of bytes that it must write with escapes.
    const near_cap: usize = if (shape == 5) data_cap / 2 else data_cap;
    var target: usize = switch (mode) {
        0 => script.next() % 64 + 1,
        1 => near_cap - 24 + @as(usize, script.next() % 48),
        2 => 3 * data_cap,
        else => 100 * 1024,
    };
    const letters = [_][]const u8{ "a", "\u{e9}", "\u{20ac}", "\u{1f600}" };
    const classes = [_][]const u8{ "\"", "\\", "\x07", "\n", "\"\\\x07", "\\\"" };
    const letter = letters[script.next() % letters.len];
    const class = classes[script.next() % classes.len];
    const quoted = script.next() % 2 == 0;
    const heavy = script.next() % 2 == 1;
    const unit = if (shape == 5 or heavy) class else letter;
    if (heavy and shape != 5 and mode == 1) target = data_cap / 2 - 24 + target % 48;
    // The text of the data's one string, as many whole units as fit the target.
    var text: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    while (text.items.len + unit.len <= target) : (count += 1) {
        if (shape != 5 and !heavy and quoted and count % 7 == 6) {
            try text.append(a, '"');
        } else try text.appendSlice(a, unit);
    }
    const string = try std.json.Stringify.valueAlloc(a, text.items, .{});
    // The script's bytes after these are the whitespace; past its end they read as none, so a saved input without them
    // is the compact JSON it was.
    const second = script.next() % 2 == 1;
    const data: ?[]const u8 = switch (shape) {
        0 => null,
        1 => "null",
        2, 3, 4 => try spacedErrorData(a, &script, shape, string, second),
        else => text.items,
    };

    const kept = (try keptFailure(a, code, data)).failure.data;

    // The law: a -32042's data and an absent or null data are left out. Longer than the cap, data
    // that the host reads is cut as one JSON string literal of the longest prefix of its compact
    // text whose quotes and escapes fit the cap and that ends where a character ends, then a
    // marker; data that is too long to read is cut the same way from its own text; and data the
    // host cannot read safely (not UTF-8, not JSON, nested too deep) is left out. What fits the cap is
    // held as its compact text. So what the model sees is bounded and is valid JSON.
    if (code == -32042 or shape < 2) {
        try testing.expectEqual(@as(?[]const u8, null), kept);
        return;
    }
    const raw = data.?;
    // What the host should read, worked out without `compactText`: the data must be JSON, and the model
    // sees it with no spaces outside its strings, though the server wrote spaces, tabs and line breaks between
    // the tokens. The only number is 0, which `std.json` writes as it is.
    var source: []const u8 = raw;
    if (raw.len <= data_parse_max) {
        if (!try std.json.validate(a, raw)) {
            try testing.expectEqual(@as(?[]const u8, null), kept);
            return;
        }
        source = try withoutSpaces(a, raw);
        if (source.len <= data_cap) {
            const held = kept orelse return error.TestUnexpectedResult;
            try expectNoSpaceOutsideStrings(held);
            const want = try json_decode.parseFromSliceLeaky(std.json.Value, a, raw, .{});
            const got = try json_decode.parseFromSliceLeaky(std.json.Value, a, held, .{});
            try testing.expect(jsonEqual(want, got));
            return;
        }
    }
    const held = kept orelse {
        // Only data that no text holds is left out of a cut.
        try testing.expect(!std.unicode.utf8ValidateSlice(raw));
        return;
    };
    try expectCutOf(a, source, held);
}

/// `raw` without the whitespace outside its strings.
fn withoutSpaces(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_string = false;
    var escaped = false;
    for (raw) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') in_string = false;
        } else if (byte == '"') {
            in_string = true;
        } else if (std.ascii.isWhitespace(byte)) continue;
        try out.append(a, byte);
    }
    return out.items;
}

fn expectNoSpaceOutsideStrings(text: []const u8) !void {
    var in_string = false;
    var escaped = false;
    for (text) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') in_string = false;
        } else if (byte == '"') {
            in_string = true;
        } else try testing.expect(!std.ascii.isWhitespace(byte));
    }
}

fn jsonEqual(x: std.json.Value, y: std.json.Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .bool => |v| v == y.bool,
        .integer => |v| v == y.integer,
        .float => |v| v == y.float,
        .number_string => |v| std.mem.eql(u8, v, y.number_string),
        .string => |v| std.mem.eql(u8, v, y.string),
        .array => |v| {
            if (v.items.len != y.array.items.len) return false;
            for (v.items, y.array.items) |item, other| if (!jsonEqual(item, other)) return false;
            return true;
        },
        .object => |v| {
            if (v.count() != y.object.count()) return false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = y.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonEqual(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
    };
}

test "a failed call's error data is kept whole or cut at a character, within the cap, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzErrorData, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").mcp_error_data.*),
    });
}

test "every saved input of the mcp_error_data fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_error_data, mcp_error_data_buffer_bytes);
}

test "a session past the owner's key limit runs the extra server itself" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("keys");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    // One more server than the owner gives one session, each with its own name
    // and so its own key.
    const count = owner_core.max_keys_per_client + 1;
    var names: [count][16]u8 = undefined;
    var configs: [count]mcp_contract.McpServerConfig = undefined;
    for (&configs, &names, 0..) |*server, *name, i| {
        name.* = "srv-000000000000".*;
        name.*[14] = "0123456789abcdef"[i / 16];
        name.*[15] = "0123456789abcdef"[i % 16];
        server.* = .{ .name = name, .command = f.server };
    }
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The owner takes the first 32 and runs them.
    for (configs[0..owner_core.max_keys_per_client]) |server| {
        const listed = try r.tools(a, server.name, null);
        try testing.expectEqual(@as(usize, 1), listed.tools.len);
    }
    // The 33rd is refused a key, so this session runs it itself and still
    // lists its tools.
    const extra = try r.tools(a, configs[owner_core.max_keys_per_client].name, null);
    try testing.expectEqual(@as(usize, 1), extra.tools.len);
    // The refusal cost the connection nothing: a key the owner runs answers
    // again.
    const again = try r.tools(a, configs[0].name, null);
    try testing.expectEqual(@as(usize, 1), again.tools.len);
}

test "a login on a shared stdio server is NotHttp, and a saved login passes it by" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("login");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The owner runs it, so this session only routes to it: a shared server is
    // stdio, so a login is an answer (NotHttp), never a failed assert.
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    try testing.expectError(error.NotHttp, r.login("fake", false, null));
    // The saved-login path passes a shared stdio server by the same way.
    try r.pickUpLogins();
}

test "a shared server's status comes from the owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("status");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const listed = try r.tools(a, "fake", null);
    try testing.expectEqual(@as(usize, 1), listed.tools.len);
    const listed_status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, listed_status.state);
    try testing.expectEqual(@as(usize, 1), listed_status.tools);
    try testing.expectEqualStrings("2025-11-25", listed_status.version.?);
    try testing.expect(!listed_status.needs_login and !listed_status.signed_in and !listed_status.signing_in);
}

test "a reload that changes a shared server's env ends this session's call on it, and the next call works" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("reload");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    var one = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("one") }};
    var two = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("two") }};
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server, .env = &one }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var first: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &first });
    // The owner has the call: it went out after the listing. A fixed window is
    // needed because nothing tells the session its call reached the owner.
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server, .env = &two }};
    const done = try r.reload(&after, &f.inherited);
    caller.join();
    const ended = first orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.outcome == .cancelled);
    try testing.expect(!done.kept[0]);

    // The new key starts its own server, and answers.
    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
}

test "a reload that removes a shared server ends this session's call on it, and says a server was dropped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("removed");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var first: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &first });
    // The owner has the call: it went out after the listing. A fixed window is
    // needed because nothing tells the session its call reached the owner.
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const done = try r.reload(&.{}, &f.inherited);
    caller.join();
    const ended = first orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.outcome == .cancelled);
    // A subagent's view from before must stop matching, so the catalog bumps.
    try testing.expect(done.dropped);
    try testing.expectEqual(@as(usize, 0), r.resolved.servers.len);
}

test "a shared server runs in this session when no owner can start" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The owner's socket path must fit a Unix address; this home cannot.
    const home = "/tmp/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/home";
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The adapter refused this home at start, so every server runs here.
    try testing.expect(r.shared == null);
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a shared server runs in this session when no owner answers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("nobody");
    defer freeSharedHome(home);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The first call waits for an owner that never comes, then answers here.
    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
    // The adapter is still there; the server's slot moved into this session.
    try testing.expect(r.shared != null and !r.shared.?.has("fake"));
}

/// Waits until a runtime's only server reads ready, or fails.
fn waitReady(r: *Runtime, a: Allocator) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 2_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if ((try r.statuses(a))[0].state == .ready) return;
        // Polls the status the other session publishes, bounded above.
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.ServerNeverReady;
}

test "two runtimes share one server through one owner, and one leaving keeps the other's call working" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("pair");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var first: Runtime = undefined;
    try first.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var first_up = true;
    defer if (first_up) first.deinit();
    var second: Runtime = undefined;
    try second.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer second.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first_pid = try pidOf(&first, a, "fake");
    const second_pid = try pidOf(&second, a, "fake");
    try testing.expectEqualStrings(first_pid, second_pid);
    const pid = try testing_pid.parse(first_pid);

    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &second, &cancel, &outcome });
    // The second session's call must be in flight before the first leaves; a
    // fixed window is needed because nothing tells the session that it is.
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    // The second session hears where the server already is when it joins.
    try waitReady(&second, a);
    // The first session leaves; the second still holds the server.
    first.deinit();
    first_up = false;
    try testing.expect(try running(pid));
    try waitReady(&second, a);

    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    try testing.expect(try running(pid));
}

test "an owner that dies ends a call in flight as lost, and the next call starts a new owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("orphan");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    var served: ?std.Thread = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        if (served) |thread| thread.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_pid = try pidOf(&r, a, "fake");

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var in_flight: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &in_flight });
    // The call must be in flight when the owner dies; a fixed window is needed
    // because nothing tells the session that the owner took it.
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    // The owner dies under the call: what it was running may have run.
    stop.store(true, .release);
    served.?.join();
    served = null;
    caller.join();
    const ended = in_flight orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.maybe_ran);

    // The next call starts a new owner, with a new server.
    stop.store(false, .release);
    served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    try waitForOwner(home);
    const second_pid = try pidOf(&r, a, "fake");
    try testing.expect(!std.mem.eql(u8, first_pid, second_pid));
}

test "deinit while a shared call waits ends it and returns" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("leaving");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var up = true;
    defer if (up) r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try pidOf(&r, arena.allocator(), "fake");

    const Waiter = struct {
        fn run(runtime: *Runtime, err_out: *?Error, outcome: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch |err| {
                err_out.* = err;
                return;
            };
            if (result == .ended) outcome.* = result.ended.outcome;
        }
    };
    var err_out: ?Error = null;
    var outcome: ?engine.Outcome = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &r, &err_out, &outcome });
    // The call must be waiting when the runtime is torn down; a fixed window
    // is needed because nothing tells the session that the owner took it.
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    r.deinit();
    up = false;
    const took = std.Io.Clock.awake.now(testing.io).toMilliseconds() - started;
    waiter.join();
    try testing.expect(took < 5_000);
    if (outcome) |how| {
        try testing.expectEqual(engine.Outcome.cancelled, how);
    } else if (err_out) |err| {
        try testing.expect(err == error.Stopped or err == error.Cancelled);
    } else return error.TheCallNeverEnded;
}

test "mod pin lifetime holds version across reload until retired server exits and counts per slot" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Server script that sleeps 350ms on slow tool call before replying and exits on stdin EOF.
    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = server_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"},\"s2\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
        .{ .name = "s2", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    var up = true;
    defer if (up) r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Start both servers from v1 so both slots hold active child processes.
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "s1", null)).tools.len);
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "s2", null)).tools.len);

    // Update alpha to v2 so v2 is available on disk while we test per-slot
    // counting on v1.
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);

    // Move only s1 to v2 while keeping s2 on v1 so v1 drops from `in_list`
    // and its `s1` slot retires, leaving only `s2` on v1 (`slots == 1`).
    const cfgs_mid = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
        .{ .name = "s2", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    _ = try r.reloadWithPins(&cfgs_mid, &f.inherited, &pins_v2, mods_root);

    // Even after retired s1(v1) exits, s2(v1) still keeps v1 pinned (slots count > 0 -> release_on_first_exit prevented).
    try testing.io.sleep(.fromMilliseconds(150), .awake);
    var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
    defer mods_dir.close(testing.io);
    var pins_dir = try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io);
    if (pins_dir) |*pd| {
        defer pd.close(testing.io);
        var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
        const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);
        switch (try mods.pins.tryAcquireExclusive(testing.io, pd.*, folder_v1)) {
            .busy => {},
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                return error.TestUnexpectedResult;
            },
        }
    }

    // Now drop s2(v1) by reloading to v2 only -> once retired s2(v1) exits, v1 pin releases and v1 folder is collected.
    var pins_v2b = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2b.deinit(testing.allocator);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };
    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2b, mods_root);

    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);

    // Normal deinit stops s1(v2) before releasing v2's pin.
    r.deinit();
    up = false;
}

test "reload keeps old mod pin held while retired server is still exiting (ModServe release_on_reload)" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    // Ignore TERM and sleep 350ms after stdin EOF so the retired process outlives `reloadWithPins`.
    const slow_exit_body = try testing.allocator.print("#!/bin/sh\ntrap '' TERM\n{s}\nsleep 0.35\n", .{server_body});
    defer testing.allocator.free(slow_exit_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = slow_exit_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1), (try r.tools(arena.allocator(), "s1", null)).tools.len);

    // Update to v2 and reload: v1 is completely absent from the new list, yet its retired slot is still running.
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };

    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2, mods_root);

    // Immediately after reloadWithPins returns, v1 MUST still be pinned while its retired server sleeps.
    {
        var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
        defer mods_dir.close(testing.io);
        var pins_dir = (try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io)).?;
        defer pins_dir.close(testing.io);
        var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
        const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);
        switch (try mods.pins.tryAcquireExclusive(testing.io, pins_dir, folder_v1)) {
            .busy => {},
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                return error.TestUnexpectedResult;
            },
        }
    }

    // Once the retired server finishes its 350ms sleep and exits, v1 is unpinned and collected.
    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}

test "HTTP mod server with same URL across versions does not pin old version across reload" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://127.0.0.1:1/mcp\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);

    const cfgs_http = [_]mcp_contract.McpServerConfig{
        .{ .name = "web", .source = .mod, .scope = .profile, .mod_name = "alpha", .transport = .http, .url = "https://127.0.0.1:1/mcp" },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_http, &f.inherited, opts);
    defer r.deinit();

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://127.0.0.1:1/mcp\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    _ = try r.reloadWithPins(&cfgs_http, &f.inherited, &pins_v2, mods_root);

    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}

test "reload releases old pin and runs store cleanup detached without waiting on store lock" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = server_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1), (try r.tools(arena.allocator(), "s1", null)).tools.len);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    // Hold alpha's store lock across the reload so synchronous collect would stall for `ops.lock_deadline_ms` (2s).
    const ops = mods.realOps();
    var store_lock = switch (try ops.acquire_lock(ops.ctx, ops.io, mods_root, "alpha", ops.lock_deadline_ms)) {
        .acquired => |lock| lock,
        .busy => return error.TestUnexpectedResult,
    };
    var store_lock_held = true;
    defer if (store_lock_held) store_lock.release(ops.io);

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };

    const reload_started = io_mod.milliTimestamp();
    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2, mods_root);

    // Wait until the retired slot is destroyed (v1's pin lock becomes free).
    var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
    defer mods_dir.close(testing.io);
    var pins_dir = (try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io)).?;
    defer pins_dir.close(testing.io);
    var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
    const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);

    var pin_free = false;
    for (0..40) |_| {
        switch (try mods.pins.tryAcquireExclusive(testing.io, pins_dir, folder_v1)) {
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                pin_free = true;
                break;
            },
            .busy => try testing.io.sleep(.fromMilliseconds(25), .awake),
        }
    }
    try testing.expect(pin_free);

    // Runtime answers well under the 2s store lock deadline because cleanup is detached.
    _ = try r.statuses(arena.allocator());
    const elapsed_ms = io_mod.milliTimestamp() - reload_started;
    try testing.expect(elapsed_ms < @as(i64, @intCast(ops.lock_deadline_ms)));

    // While the store lock is held, v1's folder remains on disk.
    try std.Io.Dir.accessAbsolute(testing.io, v1_path, .{});

    // Releasing the store lock before the deadline lets the detached cleanup delete v1.
    store_lock_held = false;
    store_lock.release(ops.io);
    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}

test "a cancel of a task that waits on the owner for its request stays requested once the request ends" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var cancel: std.atomic.Value(bool) = .init(false);
    const Caller = struct {
        /// Whether the task's cancel is still requested once its call ended.
        fn run(runtime: *Runtime, flag: *std.atomic.Value(bool)) bool {
            var a: std.heap.ArenaAllocator = .init(testing.allocator);
            defer a.deinit();
            // The fake server never answers a call that mentions "slow": only the call's own cancel ends it.
            _ = runtime.call(a.allocator(), "fake", "echo", "{\"text\":\"slow\"}", flag, null) catch {};
            testing.io.checkCancel() catch return true;
            return false;
        }
    };
    const Ender = struct {
        /// Ends the call once the caller's wait caught the task's cancel, or after a limit so the test ends; whether
        /// it caught one.
        fn run(flag: *std.atomic.Value(bool), cancels: u32) bool {
            const caught = submitCanceledSince(cancels, 10_000);
            flag.store(true, .release);
            return caught;
        }
    };
    const cancels = submitCancels();
    var calling = try testing.io.concurrent(Caller.run, .{ &r, &cancel });
    var ending = testing.io.concurrent(Ender.run, .{ &cancel, cancels }) catch |err| {
        cancel.store(true, .release);
        _ = calling.cancel(testing.io);
        return err;
    };
    const still_requested = calling.cancel(testing.io);
    try testing.expect(ending.await(testing.io));
    try testing.expect(still_requested);
}
