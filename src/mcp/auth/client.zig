//! OAuth for one MCP server: the `core/auth.zig` machines, the tokens and
//! registrations they name, and the discovery, registration, and token
//! requests, made with `fetch` on the server's `io/http.zig` client.
//!
//! `server.zig` asks before every request and says how each one ended; this
//! answers with actions: what to post and with which token, which requests
//! gave up, and what the host should hear. Signing in is the host's to start
//! (`signIn`) and finish (`finishSignIn` with the URL the browser came back
//! to); the module never opens a browser.

const std = @import("std");
const core = @import("../core/auth.zig");
const discovery = @import("discovery.zig");
const oauth = @import("oauth.zig");
const http = @import("../io/http.zig");
const trace = @import("../io/trace.zig");
const wire = @import("../protocol/wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// A pre-registered client for this server's authorization server,
    /// tried before anything else.
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    /// The client ID metadata document's URL, used when the
    /// authorization server supports them and no `client_id` is set.
    client_metadata_url: ?[]const u8 = null,
    client_name: []const u8 = "fx",
    flow: core.FlowConfig = .{},
    /// A credential `save` wrote before, which the host kept
    /// securely; its tokens are used again.
    saved: ?[]const u8 = null,
    /// The resource to ask tokens for, when a bridge already asked the
    /// authorization server for it spelled another way (fx.sh asks Slack for
    /// `https://mcp.slack.com/`). Used only when it names the server's own
    /// resource, give or take a trailing slash.
    resource: ?[]const u8 = null,
    /// The scopes to ask for, space-separated, in place of those the
    /// resource metadata lists; a challenge's scopes still win.
    scopes: ?[]const u8 = null,
    /// The host decides each refresh: `refresh_due` says one is due,
    /// and the host answers with `refreshNow`, or with `restore` and a newer
    /// credential another process saved. Off, a refresh goes out at once.
    refresh_via_host: bool = false,
};

/// Why a sign-in ended without a token. `insecure_endpoint` and
/// `internal_endpoint` are a discovery that found only an authorization
/// server fx won't contact: plain HTTP, or an internal address.
pub const Failure = enum {
    discovery,
    registration,
    /// The authorization server's answer was an error, or had no code.
    response,
    /// The answer wasn't for this sign-in: its state or issuer didn't match,
    /// so nothing in it was used.
    mismatch,
    redemption,
    cancelled,
    refused,
    insecure_endpoint,
    internal_endpoint,
    /// Its metadata came as something other than JSON; the message names
    /// what (RFC 8414 §3.2, RFC 9728 §3.2).
    metadata_not_json,
    /// Its metadata moved, and the redirect was one discovery won't follow;
    /// the message names the address and why.
    metadata_redirect,
};

/// Why the server refused a token fx sent: the status, and the `error` and
/// `error_description` its challenge named, if it named them. Both are the
/// server's words, cut at `discovery.max_error_bytes` and
/// `discovery.max_description_bytes`, and borrow the `Auth` that gave them:
/// copy them before the next call into it.
pub const Rejected = struct {
    status: u16,
    code: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const Action = union(enum) {
    /// Post request `key`, again if it went out before, with the token of
    /// generation `token`: its header is `authorization(token)`.
    post: struct { key: u64, token: u32 },
    /// Request `key` ends without a usable token.
    give_up: struct { key: u64, why: core.GiveUp },
    /// Requests need a sign-in: a 401 a refresh can't fix, or a 403 asking for
    /// more scopes (`step_up`). `refused` is the refresh that ended the
    /// login, when one did. `rejected` is why the server refused the token
    /// the request carried, when it did and no refresh refusal says more.
    needs_sign_in: struct { step_up: bool, refused: ?oauth.Refusal = null, rejected: ?Rejected = null },
    /// The host opens this authorization URL; it stays valid until the next
    /// sign-in starts.
    authorize: []const u8,
    /// The tokens are held, but not yet saved: the host sends a request with
    /// them, and saves the credential once the server has answered it.
    signed_in,
    /// `message` is the authorization server's error, only from a response
    /// that passed the checks, or the token endpoint's when it
    /// gave no token.
    sign_in_failed: struct { why: Failure, message: ?[]const u8 = null },
    /// The credential to keep changed; the host writes it with
    /// `save`, which says when there is none to keep.
    save,
    /// A refresh is due (`refresh_via_host`): the host answers with
    /// `refreshNow`, or with `restore` and a newer credential.
    refresh_due,
    /// That refresh ended, or a sign-in or sign-out replaced it.
    refresh_ended,
};

/// How a request ended, as the gate needs it.
pub const Ending = union(enum) {
    /// Anything but a rejection.
    answered,
    /// 401, or 403 with a challenge, and the challenge.
    rejected: struct { status: u16, challenge: []const u8 },
    /// The client gave up on it.
    forgotten,
};

/// Keys of this module's own requests: above `server.zig`'s auxiliary keys.
const fetch_base: u64 = 3 << 62;

/// `probe`: the request a sign-in sends first, for the server's challenge.
const Stage = enum { idle, probe, resource_metadata, server_metadata, registration, token };

/// Why discovery passed over what an authorization server gave: an address fx
/// won't contact, metadata that isn't JSON, or a redirect it won't follow.
const DiscoveryRefusal = union(enum) {
    insecure,
    internal,
    /// The request was not made at all: the host is an internal address
    /// (`refused_media` holds what the client said).
    internal_addr,
    not_json,
    redirect: discovery.RedirectRefusal,
};

/// Whether discovery's refusal is `tag`.
fn refusedAs(r: ?DiscoveryRefusal, tag: std.meta.Tag(DiscoveryRefusal)) bool {
    const v = r orelse return false;
    return std.meta.activeTag(v) == tag;
}

/// What a refresh needs, from the sign-in that brought the tokens.
const Credential = struct {
    token_endpoint: []const u8,
    /// Where sign-out revokes, when the authorization server says.
    revocation_endpoint: ?[]const u8 = null,
    resource: []const u8,
    client: oauth.Client,
};

pub const Auth = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    client: *http.Client,
    server_url: []const u8,
    trace: ?*trace.Writer,
    gate: core.Gate = .{},
    flow: core.Flow,
    /// Issuers, registrations, and scope names: kept for the session.
    keep: std.heap.ArenaAllocator,
    /// One sign-in's data: reset when the next starts.
    flow_arena: std.heap.ArenaAllocator,
    /// The credential's data: replaced at each sign-in.
    cred_arena: std.heap.ArenaAllocator,
    issuers: [core.max_issuers][]const u8 = undefined,
    issuer_count: u8 = 0,
    registrations: [core.max_issuers]?oauth.Registration = @splat(null),
    scopes: oauth.ScopeSet = .{},
    /// The tokens, zeroed when they go.
    access: ?[]u8 = null,
    refresh_token: ?[]u8 = null,
    bearer: ?[]u8 = null,
    expires_at_ms: ?i64 = null,
    /// How long before expiry a request refreshes first.
    skew_ms: i64 = 30_000,
    cred: ?Credential = null,
    /// The latest challenge's resource_metadata.
    challenge_url: ?[]u8 = null,
    /// What the last sign-in asked for says: nothing yet, more scopes for a
    /// login that still works, or that the login is gone. Each says once, and
    /// a gone login can follow more scopes, never the other way.
    announced: Announced = .none,
    // The sign-in in progress.
    stage: Stage = .idle,
    redirect_uri: []const u8 = "",
    candidates: []const []const u8 = &.{},
    candidate: usize = 0,
    /// The URL of the metadata request in flight: the candidate, or where it
    /// moved to.
    fetch_url: []const u8 = "",
    /// How many redirects that request has followed.
    redirects: u8 = 0,
    prm: ?discovery.ResourceMetadata = null,
    meta: ?discovery.ServerMetadata = null,
    pkce: oauth.Pkce = undefined,
    state: [43]u8 = undefined,
    authorization_url: []const u8 = "",
    response_error: ?[]const u8 = null,
    /// Why the code wasn't redeemed, in the token endpoint's words.
    token_error: ?[]const u8 = null,
    /// Why this discovery passed over an authorization server, if it did.
    discovery_refusal: ?DiscoveryRefusal = null,
    /// The Content-Type of metadata refused as `not_json`, in the flow arena.
    refused_media: []const u8 = "",
    /// The address of a refused redirect and why, in the flow arena.
    refused_redirect: []const u8 = "",
    pending_code: ?[]const u8 = null,
    flow_key: u64 = 0,
    refresh_key: u64 = 0,
    refresh_probing: bool = false,
    /// A refresh waits for the host's answer (`refresh_via_host`).
    refresh_due: bool = false,
    /// The refresh refusal that ended the login, until a sign-in, a restored
    /// credential, a sign-out, or a discarded login.
    refusal: ?oauth.Refusal = null,
    /// A refresh of the refresh token held got no answer, so a refusal of it
    /// later says so (`oauth.Refusal.resent`). Any token answer to a refresh
    /// clears it, with or without a new refresh token.
    refresh_unanswered: bool = false,
    /// The 401 that refused a token fx sent, until a sign-in, a restored
    /// credential, a sign-out, or an answer the server accepts. Kept in
    /// place, so keeping it can't fail: status 0 is none.
    rejection_status: u16 = 0,
    rejection_code: [discovery.max_error_bytes]u8 = undefined,
    rejection_code_len: u8 = 0,
    rejection_text: [discovery.max_description_bytes]u8 = undefined,
    rejection_text_len: u16 = 0,
    /// The revocation a sign-out sent, until its answer: closing waits for it.
    revoke_key: u64 = 0,
    /// The status that revocation was answered with, 0 when it couldn't be
    /// sent or read; null until it's answered.
    revoke_answer: ?u16 = null,
    next_key: u64 = fetch_base,
    actions: std.ArrayList(Action) = .empty,

    /// `client` must outlive the `Auth`. The arenas hold token answers,
    /// refusals that quote a token, registrations, and the client secret, so
    /// they sit on `client`'s wiping allocator, which stays put while the
    /// returned `Auth` may move.
    pub fn init(io: std.Io, gpa: Allocator, client: *http.Client, server_url: []const u8, options: Options, tracer: ?*trace.Writer) Auth {
        return .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .client = client,
            .server_url = server_url,
            .trace = tracer,
            .flow = .{ .config = options.flow },
            .keep = .init(client.wipingAllocator()),
            .flow_arena = .init(client.wipingAllocator()),
            .cred_arena = .init(client.wipingAllocator()),
        };
    }

    pub fn deinit(a: *Auth) void {
        a.dropTokens();
        if (a.challenge_url) |u| a.gpa.free(u);
        a.keep.deinit();
        a.flow_arena.deinit();
        a.cred_arena.deinit();
        a.actions.deinit(a.gpa);
    }

    // ---- Requests (the gate) ----

    /// The `Authorization` value for a post of token generation `token`: none
    /// for 0, or for a token since replaced.
    pub fn authorization(a: *const Auth, token: u32) ?[]const u8 {
        return if (token != 0 and token == a.gate.gen and a.gate.held) a.bearer else null;
    }

    /// Request `key` is about to go out.
    pub fn beforeSend(a: *Auth, key: u64) Error!void {
        // The saved skew is any i64, so the sum saturates: a skew at the top of
        // i64 reaches every expiry, and an expiry at the bottom is always passed.
        const expiring = if (a.expires_at_ms) |at| a.now() +| a.skew_ms >= at else false;
        try a.stepGate(.{ .send = .{ .key = key, .expiring = expiring } });
    }

    /// Request `key` ended. False when a rejection isn't the gate's: a 403
    /// that asks for nothing the client can sign in for.
    pub fn ended(a: *Auth, key: u64, how: Ending) Error!bool {
        switch (how) {
            .answered => {
                a.rejection_status = 0;
                try a.stepGate(.{ .accepted = key });
                if (a.flow.auths > 0 and a.flow.token_issuer != 0) try a.stepFlow(.accepted);
            },
            .forgotten => try a.stepGate(.{ .forget = key }),
            .rejected => |r| {
                const c = try a.takeChallenge(r.challenge);
                // A refused token is named only when the request carried the newest one: a request
                // that went out with none is the lack of a login, and one that went out with a token
                // since replaced says nothing of the new login (the gate sends it again with that).
                if (r.status == 401) if (a.gate.find(key)) |sent| if (sent.g > 0 and sent.g == a.gate.token()) a.keepRejection(r.status, c);
                if (r.status == 403) {
                    if (!c.insufficient_scope) {
                        try a.stepGate(.{ .accepted = key });
                        return false;
                    }
                    // A refresh brings no new scopes; this needs a sign-in.
                    try a.stepFlow(.{ .challenged = try a.challengeScopes(c.scope) });
                    try a.stepGate(.{ .accepted = key });
                    // Kept with the login, so a sign-in in another process
                    // asks for these too.
                    try a.actions.append(a.gpa, .save);
                    try a.announce(true);
                    try a.actions.append(a.gpa, .{ .give_up = .{ .key = key, .why = .needs_sign_in } });
                    return true;
                }
                // The challenge's scopes, or none, which leaves the
                // resource metadata's.
                try a.stepFlow(.{ .challenged = try a.challengeScopes(c.scope) });
                try a.stepGate(.{ .rejected = key });
            },
        }
        return true;
    }

    /// Reads a challenge, keeping its resource_metadata for discovery.
    fn takeChallenge(a: *Auth, raw: []const u8) Error!discovery.Challenge {
        const c = (try discovery.parseChallenge(a.flow_arena.allocator(), raw)) orelse discovery.Challenge{};
        if (c.resource_metadata) |url| {
            if (a.challenge_url) |old| a.gpa.free(old);
            a.challenge_url = try a.gpa.dupe(u8, url);
        }
        return c;
    }

    /// The scopes a challenge has the next sign-in ask for: its own, which
    /// the spec makes authoritative, with the configured ones.
    fn challengeScopes(a: *Auth, list: ?[]const u8) Allocator.Error!u32 {
        const configured = a.options.scopes orelse return a.scopeBits(list);
        return try a.scopeBits(configured) | try a.scopeBits(list);
    }

    fn scopeBits(a: *Auth, list: ?[]const u8) Allocator.Error!u32 {
        return a.scopes.ofList(a.keep.allocator(), list orelse return 0);
    }

    fn stepGate(a: *Auth, event: core.GateEvent) Error!void {
        var out: core.GateOutput = .{};
        a.gate.step(event, &out);
        if (trace.on(a.trace)) |t| try core.writeGateTrace(t, "remote", &a.gate, &out);
        for (out.effects()) |effect| switch (effect) {
            .post => |p| try a.actions.append(a.gpa, .{ .post = .{ .key = p.key, .token = p.token } }),
            .refresh => try a.startRefresh(),
            // The sign-in is announced before anything gives up for it, so a
            // host woken by the give-up already knows.
            .give_up => |g| {
                if (g.why == .needs_sign_in) try a.announce(false);
                try a.actions.append(a.gpa, .{ .give_up = .{ .key = g.key, .why = g.why } });
            },
        };
        // A sign-in or sign-out replaced the refresh the host was deciding.
        if (a.refresh_due and !a.gate.refreshing) {
            a.refresh_due = false;
            try a.actions.append(a.gpa, .refresh_ended);
        }
        // Or the one already on its way: it was for the login before, so it is
        // cancelled and its answer, if one still comes, is not read
        // (`tests/tla/mcp/AuthGate.tla` SignedIn, SignOut).
        if (a.refresh_key != 0 and !a.gate.refreshing) {
            a.client.cancel(a.refresh_key);
            a.refresh_key = 0;
            a.refresh_probing = false;
            if (a.options.refresh_via_host) try a.actions.append(a.gpa, .refresh_ended);
        }
    }

    const Announced = enum { none, step_up, gone };

    fn announce(a: *Auth, step_up: bool) Allocator.Error!void {
        const said: Announced = if (step_up) .step_up else .gone;
        if (@backingInt(a.announced) >= @backingInt(said)) return;
        a.announced = said;
        try a.actions.append(a.gpa, .{
            .needs_sign_in = .{
                .step_up = step_up,
                .refused = if (step_up) null else a.refusal,
                // A refused refresh says more than the token it would have replaced.
                .rejected = if (step_up or a.refusal != null) null else a.rejection(),
            },
        });
    }

    /// Keeps what the 401's challenge said about the refused token.
    fn keepRejection(a: *Auth, status: u16, c: discovery.Challenge) void {
        a.rejection_status = status;
        a.rejection_code_len = 0;
        a.rejection_text_len = 0;
        if (c.error_code) |code| {
            a.rejection_code_len = @intCast(@min(code.len, a.rejection_code.len));
            @memcpy(a.rejection_code[0..a.rejection_code_len], code[0..a.rejection_code_len]);
        }
        if (c.description) |text| {
            a.rejection_text_len = @intCast(@min(text.len, a.rejection_text.len));
            @memcpy(a.rejection_text[0..a.rejection_text_len], text[0..a.rejection_text_len]);
        }
    }

    /// Why the server refused the token, if it did since the login came and nothing the server
    /// accepted has come since. It stays when a refresh that the 401 started gets no usable
    /// answer. Borrows `a`: copy the words before the next call into it.
    pub fn rejection(a: *const Auth) ?Rejected {
        if (a.rejection_status == 0) return null;
        return .{
            .status = a.rejection_status,
            .code = if (a.rejection_code_len > 0) a.rejection_code[0..a.rejection_code_len] else null,
            .description = if (a.rejection_text_len > 0) a.rejection_text[0..a.rejection_text_len] else null,
        };
    }

    fn startRefresh(a: *Auth) Error!void {
        if (!a.options.refresh_via_host) return a.sendRefresh();
        a.refresh_due = true;
        try a.actions.append(a.gpa, .refresh_due);
    }

    /// Sends the refresh `refresh_due` announced; nothing once a sign-in or
    /// sign-out replaced it.
    pub fn refreshNow(a: *Auth) Error!void {
        if (!a.refresh_due) return;
        a.refresh_due = false;
        try a.sendRefresh();
    }

    fn sendRefresh(a: *Auth) Error!void {
        const cred = a.cred orelse return a.refreshEnded(.failed);
        const token = a.refresh_token orelse return a.refreshEnded(.failed);
        var body: std.Io.Writer.Allocating = .init(a.client.wipingAllocator());
        defer body.deinit();
        try oauth.writeTokenRequest(&body.writer, .{ .refresh = token }, cred.resource, cred.client);
        a.refresh_key = a.newKey();
        if (!try a.postAsClient(a.refresh_key, cred.token_endpoint, body.written(), "application/x-www-form-urlencoded", cred.client)) return a.refreshEnded(.failed);
    }

    fn refreshEnded(a: *Auth, how: core.Refreshed) Error!void {
        a.refresh_key = 0;
        a.refresh_probing = false;
        if (how == .refused) {
            a.dropTokens();
            try a.actions.append(a.gpa, .save);
        }
        try a.stepGate(.{ .refreshed = how });
        if (a.options.refresh_via_host) try a.actions.append(a.gpa, .refresh_ended);
    }

    // ---- Signing in (the flow) ----

    /// Starts a sign-in that will come back to `redirect_uri`, a loopback or
    /// HTTPS URL. The host hears `authorize` with the URL to open,
    /// then `signed_in` or `sign_in_failed`.
    pub fn signIn(a: *Auth, redirect_uri: []const u8) Error!void {
        if (!discovery.secureOrLoopback(redirect_uri)) return error.InvalidRedirect;
        if (a.flow.phase == .idle) {
            if (a.stage == .probe) return;
            // The last sign-in's data, a refusal that quotes its code among
            // it, goes back wiped now, none of it kept to be written over.
            _ = a.flow_arena.reset(.free_all);
            a.token_error = null;
            a.discovery_refusal = null;
            a.redirect_uri = try a.flow_arena.allocator().dupe(u8, redirect_uri);
            // With no challenge seen, one request without a token asks the
            // server where its metadata is and what scope it wants, so the
            // sign-in starts knowing both.
            if (a.challenge_url == null) {
                a.stage = .probe;
                a.flow_key = a.newKey();
                a.client.fetch(a.flow_key, .post, a.server_url, probe_body, "application/json", &.{.{ .name = "accept", .value = "application/json, text/event-stream" }}) catch {
                    a.stage = .idle;
                    return a.stepFlow(.sign_in);
                };
                return;
            }
        }
        try a.stepFlow(.sign_in);
    }

    const probe_body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"server/discover\",\"params\":{}}";

    /// The URL the browser came back to after the authorization request.
    pub fn finishSignIn(a: *Auth, callback: []const u8) Error!void {
        if (a.flow.phase != .authorizing) return;
        const issuer = a.issuers[a.flow.flow_issuer - 1];
        const fa = a.flow_arena.allocator();
        const r = oauth.parseResponse(fa, callback, a.redirect_uri) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not the redirect the flow asked for: it fails every check.
            else => oauth.Response{},
        };
        a.response_error = if (r.err_description) |d| oauth.descriptionText(d) orelse r.err else r.err;
        a.pending_code = r.code;
        try a.stepFlow(.{ .responded = oauth.checkResponse(r, &a.state, issuer, a.meta.?.iss_supported) });
    }

    pub fn cancelSignIn(a: *Auth) Error!void {
        if (a.stage == .probe) {
            a.client.cancel(a.flow_key);
            a.flow_key = 0;
            a.stage = .idle;
            return a.actions.append(a.gpa, .{ .sign_in_failed = .{ .why = .cancelled } });
        }
        if (a.flow.phase != .idle) try a.stepFlow(.cancel);
    }

    /// Revokes the refresh token, or else the access token, where the
    /// authorization server takes revocations (RFC 7009), without waiting
    /// for the answer, and forgets the tokens. Registrations stay. Closing
    /// waits for the answer.
    pub fn signOut(a: *Auth) Error!void {
        if (a.cred) |cred| if (cred.revocation_endpoint) |endpoint| if (a.refresh_token orelse a.access) |token| {
            var body: std.Io.Writer.Allocating = .init(a.client.wipingAllocator());
            defer body.deinit();
            const hint = if (a.refresh_token != null) "refresh_token" else "access_token";
            try oauth.writeTokenRequest(&body.writer, .{ .revoke = .{ .token = token, .hint = hint } }, "", cred.client);
            const key = a.newKey();
            a.revoke_key = key;
            a.revoke_answer = null;
            if (!try a.postAsClient(key, endpoint, body.written(), "application/x-www-form-urlencoded", cred.client)) a.revoke_key = 0;
        };
        a.forgetLogin();
        try a.actions.append(a.gpa, .save);
        try a.stepFlow(.signed_out);
        try a.stepGate(.signed_out);
    }

    /// Forgets the tokens a sign-in just brought, which the server refused:
    /// nothing is revoked and nothing is saved, so the login the store holds
    /// stays as it was. Registrations stay.
    pub fn discardLogin(a: *Auth) Error!void {
        a.forgetLogin();
        try a.stepFlow(.signed_out);
        try a.stepGate(.signed_out);
    }

    /// Writes the credential to keep, a JSON object with the
    /// tokens, their expiry, and what a refresh and a revocation need. False
    /// when there is none, and the host forgets what it kept.
    pub fn save(a: *const Auth, w: *std.Io.Writer) std.Io.Writer.Error!bool {
        const cred = a.cred orelse return false;
        const access = a.access orelse return false;
        var json: std.json.Stringify = .{ .writer = w };
        // The scopes the token was asked with, and those a step-up still
        // owes, for the next sign-in.
        var granted: [oauth.max_scopes][]const u8 = undefined;
        var owed: [oauth.max_scopes][]const u8 = undefined;
        try json.write(.{
            .access = access,
            .refresh = a.refresh_token,
            .expires_at_ms = a.expires_at_ms,
            .skew_ms = a.skew_ms,
            .token_endpoint = cred.token_endpoint,
            .revocation_endpoint = cred.revocation_endpoint,
            .resource = cred.resource,
            .client_id = cred.client.id,
            .client_secret = cred.client.secret,
            .method = @tagName(cred.client.method),
            .scope = a.scopes.namesOf(a.flow.granted, &granted),
            .step_up = a.scopes.namesOf(a.flow.challenge & ~a.flow.granted, &owed),
        });
        return true;
    }

    /// Takes back a credential `save` wrote: its tokens are held again, so
    /// requests carry them and a refresh can renew them. One that can't be
    /// read, whose access token isn't valid, or whose endpoints
    /// discovery may not reach for this server, is ignored: false, and the
    /// credential in use stays.
    pub fn restore(a: *Auth, saved: []const u8) Error!bool {
        const names = [_][]const u8{ "access", "refresh", "expires_at_ms", "skew_ms", "token_endpoint", "revocation_endpoint", "resource", "client_id", "client_secret", "method", "scope", "step_up" };
        var raw: [names.len]?[]const u8 = undefined;
        wire.objectFields(saved, &names, &raw) catch return false;
        // Checked before the credential in use is replaced, so an ignored one
        // leaves it whole.
        var scratch: std.heap.ArenaAllocator = .init(a.client.wipingAllocator());
        defer scratch.deinit();
        var text: [names.len]?[]const u8 = undefined;
        for (raw, &text) |r, *t| t.* = if (r) |v| try wire.decodeString(scratch.allocator(), v) else null;
        const access = text[0] orelse return false;
        if (!oauth.validToken(access)) return false;
        const method = std.meta.stringToEnum(oauth.Method, text[9] orelse return false) orelse return false;
        const token_endpoint = text[4] orelse return false;
        if (!discovery.fetchable(token_endpoint, a.server_url)) return false;
        if (text[5]) |revocation| if (!discovery.fetchable(revocation, a.server_url)) return false;
        const resource = text[6] orelse return false;
        const client_id = text[7] orelse return false;
        a.clearCredential();
        const ca = a.cred_arena.allocator();
        // check_alloc_literals: `ca` is `a.cred_arena.allocator()`, the credential's `std.heap.ArenaAllocator`.
        a.cred = .{
            .token_endpoint = try ca.dupe(u8, token_endpoint),
            .revocation_endpoint = if (text[5]) |v| try ca.dupe(u8, v) else null,
            .resource = try ca.dupe(u8, resource),
            // check_alloc_literals: `ca` is `a.cred_arena.allocator()`, the credential's `std.heap.ArenaAllocator`.
            .client = .{ .id = try ca.dupe(u8, client_id), .secret = if (text[8]) |v| try ca.dupe(u8, v) else null, .method = method },
        };
        a.dropTokens();
        try a.storeTokens(.{ .access = access, .refresh = text[1], .expires_in = null });
        a.expires_at_ms = if (raw[2]) |v| std.fmt.parseInt(i64, v, 10) catch null else null;
        if (raw[3]) |v| a.skew_ms = std.fmt.parseInt(i64, v, 10) catch a.skew_ms;
        // Before any sign-in step, as the model's Init.
        a.flow.granted = if (raw[10]) |v| try a.scopes.ofArray(a.keep.allocator(), v) else 0;
        a.flow.challenge = if (raw[11]) |v| try a.scopes.ofArray(a.keep.allocator(), v) else 0;
        // A new login, as after a sign-in: when it stops working, that is
        // announced too, with its own reason.
        a.announced = .none;
        a.refusal = null;
        a.rejection_status = 0;
        try a.stepGate(.{ .signed_in = .{ .refreshable = a.refresh_token != null } });
        return true;
    }

    fn stepFlow(a: *Auth, event: core.FlowEvent) Error!void {
        var out: core.FlowOutput = .{};
        a.flow.step(event, &out);
        if (trace.on(a.trace)) |t| try core.writeFlowTrace(t, "remote", &a.flow, &out);
        for (out.effects()) |effect| switch (effect) {
            .discover => {
                a.prm = null;
                a.meta = null;
                a.discovery_refusal = null;
                a.refused_media = "";
                a.refused_redirect = "";
                a.candidates = try discovery.resourceMetadataUrls(a.flow_arena.allocator(), a.server_url, a.challenge_url);
                a.candidate = 0;
                try a.fetchCandidate(.resource_metadata);
            },
            .register => try a.register(),
            .authorize => |mask| try a.authorize(mask),
            .redeem => try a.redeem(),
            .drop_token => {
                a.forgetLogin();
                try a.actions.append(a.gpa, .save);
                try a.stepGate(.signed_out);
            },
            .signed_in => {
                a.announced = .none;
                a.refusal = null;
                a.rejection_status = 0;
                try a.stepGate(.{ .signed_in = .{ .refreshable = a.refresh_token != null } });
                try a.actions.append(a.gpa, .signed_in);
            },
            .failed => |f| {
                a.stage = .idle;
                const why: Failure = switch (f.stage) {
                    // The core lets a response's error show exactly when its
                    // state and issuer were checked and matched.
                    .response => if (f.show_error) .response else .mismatch,
                    inline else => |s| @field(Failure, @tagName(s)),
                };
                const refusal: ?DiscoveryRefusal = if (why == .discovery) a.discovery_refusal else if ((why == .registration or why == .redemption) and refusedAs(a.discovery_refusal, .internal_addr)) .{ .internal_addr = {} } else null;
                try a.actions.append(a.gpa, .{ .sign_in_failed = .{
                    .why = if (refusal) |r| switch (r) {
                        .insecure => .insecure_endpoint,
                        .internal, .internal_addr => .internal_endpoint,
                        .not_json => .metadata_not_json,
                        .redirect => .metadata_redirect,
                    } else why,
                    .message = if (refusedAs(refusal, .internal_addr)) a.refused_media else if (f.show_error) a.response_error else if (f.stage == .redemption) a.token_error else if (refusal) |r| switch (r) {
                        .not_json => a.refused_media,
                        .redirect => a.refused_redirect,
                        else => null,
                    } else null,
                } });
            },
            .refused => try a.actions.append(a.gpa, .{ .sign_in_failed = .{ .why = .refused } }),
        };
    }

    /// Fetches the stage's next candidate URL, or ends discovery without one.
    fn fetchCandidate(a: *Auth, stage: Stage) Error!void {
        while (a.candidate < a.candidates.len) {
            const url = a.candidates[a.candidate];
            a.candidate += 1;
            // The authorization server's metadata only from hosts discovery may reach.
            if (stage == .server_metadata) if (discovery.refusal(url, a.server_url)) |r| {
                a.discovery_refusal = switch (r) {
                    .insecure => .{ .insecure = {} },
                    .internal => .{ .internal = {} },
                };
                continue;
            };
            a.stage = stage;
            a.flow_key = a.newKey();
            a.fetch_url = url;
            a.redirects = 0;
            a.client.fetch(a.flow_key, .get, url, null, "", &.{.{ .name = "accept", .value = "application/json" }}) catch continue;
            return;
        }
        a.stage = .idle;
        try a.stepFlow(.{ .discovered = .{ .issuer = 0, .scopes = 0 } });
    }

    /// A pre-registered client, else a client ID metadata document
    /// when the server supports them, else Dynamic Client Registration.
    fn register(a: *Auth) Error!void {
        const meta = a.meta.?;
        const issuer = a.flow.flow_issuer;
        if (a.options.client_id) |id| {
            a.registrations[issuer - 1] = .{ .client_id = id, .client_secret = a.options.client_secret };
            return a.stepFlow(.{ .registered = true });
        }
        if (meta.cimd_supported) if (a.options.client_metadata_url) |url| {
            a.registrations[issuer - 1] = .{ .client_id = url, .method = .none };
            return a.stepFlow(.{ .registered = true });
        };
        const endpoint = meta.registration_endpoint orelse return a.stepFlow(.{ .registered = false });
        var body: std.Io.Writer.Allocating = .init(a.gpa);
        defer body.deinit();
        try oauth.writeRegistration(&body.writer, a.options.client_name, a.redirect_uri);
        a.stage = .registration;
        a.flow_key = a.newKey();
        a.post(a.flow_key, endpoint, body.written(), "application/json", null) catch return a.stepFlow(.{ .registered = false });
    }

    fn authorize(a: *Auth, mask: u32) Error!void {
        const fa = a.flow_arena.allocator();
        const meta = a.meta.?;
        const reg = a.registrations[a.flow.flow_issuer - 1].?;
        var random: [64]u8 = undefined;
        a.io.random(&random);
        a.pkce = .init(random[0..32].*);
        a.state = oauth.state(random[32..64].*);
        // Offline_access when the authorization server lists it.
        const offline = if (meta.scopes) |s| (wire.arrayHasString(s, "offline_access") catch false) else false;
        var url: std.Io.Writer.Allocating = .init(fa);
        try oauth.writeAuthorizationUrl(&url.writer, .{
            .endpoint = meta.authorization_endpoint,
            .client_id = reg.client_id,
            .redirect_uri = a.redirect_uri,
            .scope = try a.scopes.list(fa, mask, offline),
            .state = &a.state,
            .challenge = &a.pkce.challenge,
            .resource = a.tokenResource(),
        });
        a.authorization_url = url.written();
        try a.actions.append(a.gpa, .{ .authorize = a.authorization_url });
    }

    /// The resource tokens are asked for: the metadata's, or the host's
    /// spelling of the same one.
    fn tokenResource(a: *const Auth) []const u8 {
        const own = a.prm.?.resource;
        const wanted = a.options.resource orelse return own;
        return if (std.mem.eql(u8, std.mem.trimEnd(u8, wanted, "/"), std.mem.trimEnd(u8, own, "/"))) wanted else own;
    }

    fn redeem(a: *Auth) Error!void {
        const meta = a.meta.?;
        const reg = a.registrations[a.flow.flow_issuer - 1].?;
        const client: oauth.Client = .{ .id = reg.client_id, .secret = reg.client_secret, .method = oauth.chooseMethod(reg.method, reg.client_secret != null, meta.auth_methods) };
        var body: std.Io.Writer.Allocating = .init(a.client.wipingAllocator());
        defer body.deinit();
        try oauth.writeTokenRequest(&body.writer, .{ .code = .{ .code = a.pending_code.?, .verifier = &a.pkce.verifier, .redirect_uri = a.redirect_uri } }, a.tokenResource(), client);
        a.stage = .token;
        a.flow_key = a.newKey();
        if (!try a.postAsClient(a.flow_key, meta.token_endpoint, body.written(), "application/x-www-form-urlencoded", client)) {
            a.token_error = "its token endpoint couldn't be reached";
            return a.stepFlow(.{ .redeemed = false });
        }
    }

    /// The revocation still on its way, if a sign-out sent one.
    pub fn revoking(a: *const Auth) ?u64 {
        return if (a.revoke_key == 0) null else a.revoke_key;
    }

    /// The refresh refusal that ended the login, as `refusal` holds it.
    pub fn lastRefusal(a: *const Auth) ?oauth.Refusal {
        return a.refusal;
    }

    /// The status the last sign-out's revocation was answered with, as
    /// `revoke_answer` holds it.
    pub fn revocationAnswer(a: *const Auth) ?u16 {
        return a.revoke_answer;
    }

    /// The answer to one of this module's requests. False when `key` isn't one.
    /// `answer` and `location` last only until the client's next `next`; what
    /// is read from them is read from a copy kept as long as it's needed.
    /// `media` is its Content-Type: metadata must be JSON; `challenge` its
    /// `WWW-Authenticate`, which only a sign-in's probe reads; `location` its
    /// `Location`, which only a metadata fetch follows.
    pub fn fetched(a: *Auth, key: u64, status: u16, media: []const u8, challenge: ?[]const u8, location: ?[]const u8, answer: []const u8) Error!bool {
        if (key == 0) return false;
        if (key == a.revoke_key) {
            a.revoke_key = 0;
            a.revoke_answer = status;
            return true;
        }
        if (key == a.refresh_key) {
            try a.onRefreshAnswer(status, answer);
            return true;
        }
        if (key != a.flow_key) return key >= fetch_base;
        a.flow_key = 0;
        const fa = a.flow_arena.allocator();
        // A metadata document that moved is fetched where it now is.
        if ((a.stage == .resource_metadata or a.stage == .server_metadata) and moved(status)) {
            try a.metadataMoved(a.stage, location);
            return true;
        }
        if (status == 0) if (a.client.refusedError(key)) |msg| {
            a.refused_media = try fa.dupe(u8, msg);
            a.discovery_refusal = .{ .internal_addr = {} };
        };
        // A token answer is read from a scratch copy that goes back wiped as
        // this returns: `keepCredential` keeps its own copies of the tokens.
        var scratch: std.heap.ArenaAllocator = .init(a.client.wipingAllocator());
        defer scratch.deinit();
        // A registration outlives the sign-in; the rest lasts as long as it.
        const body = try (switch (a.stage) {
            .registration => a.keep.allocator(),
            .token => scratch.allocator(),
            else => fa,
        }).dupe(u8, answer);
        // Metadata that came as something else isn't read; the sign-in
        // names what came if no other candidate has JSON.
        if ((a.stage == .resource_metadata or a.stage == .server_metadata) and status == 200 and !http.isJson(media)) {
            a.discovery_refusal = .{ .not_json = {} };
            a.refused_media = try fa.dupe(u8, media);
            try a.fetchCandidate(a.stage);
            return true;
        }
        switch (a.stage) {
            .idle => {},
            .probe => {
                a.stage = .idle;
                // A 401, or a 403 asking for scopes, says where the metadata
                // is and what to ask for; anything else leaves the
                // well-known places.
                if (status == 401 or status == 403) if (challenge) |raw| {
                    const c = try a.takeChallenge(raw);
                    // The probe's challenge is for the probe: a step-up
                    // still owed is asked for with it.
                    try a.stepFlow(.{ .challenged = try a.challengeScopes(c.scope) | a.flow.challenge });
                };
                try a.stepFlow(.sign_in);
            },
            .resource_metadata => {
                if (status == 200) if (discovery.parseResourceMetadata(fa, body, a.server_url)) |prm| {
                    a.prm = prm;
                    a.discovery_refusal = null;
                    a.candidates = try discovery.serverMetadataUrls(fa, prm.issuer);
                    a.candidate = 0;
                    try a.fetchCandidate(.server_metadata);
                    return true;
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                try a.fetchCandidate(.resource_metadata);
            },
            .server_metadata => {
                const prm = a.prm.?;
                if (status == 200) if (discovery.parseServerMetadata(fa, body, prm.issuer, a.server_url)) |meta| {
                    a.meta = meta;
                    a.discovery_refusal = null;
                    a.stage = .idle;
                    const issuer = try a.internIssuer(prm.issuer);
                    const defaults = if (a.options.scopes) |s|
                        try a.scopes.ofList(a.keep.allocator(), s)
                    else if (prm.scopes) |s|
                        try a.scopes.ofArray(a.keep.allocator(), s)
                    else
                        0;
                    try a.stepFlow(.{ .discovered = .{ .issuer = issuer, .scopes = defaults } });
                    return true;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InsecureEndpoint => a.discovery_refusal = .{ .insecure = {} },
                    error.InternalEndpoint => a.discovery_refusal = .{ .internal = {} },
                    else => {},
                };
                try a.fetchCandidate(.server_metadata);
            },
            .registration => {
                a.stage = .idle;
                if (status == 200 or status == 201) if (oauth.parseRegistration(a.keep.allocator(), body)) |reg| {
                    a.registrations[a.flow.flow_issuer - 1] = reg;
                    try a.stepFlow(.{ .registered = true });
                    return true;
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                try a.stepFlow(.{ .registered = false });
            },
            .token => {
                a.stage = .idle;
                if (status == 200) if (oauth.parseToken(scratch.allocator(), body)) |token| {
                    try a.keepCredential(token);
                    try a.stepFlow(.{ .redeemed = true });
                    return true;
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                a.token_error = try oauth.tokenFailure(fa, status, body);
                try a.stepFlow(.{ .redeemed = false });
            },
        }
        return true;
    }

    /// Whether `status` says the answer is somewhere else.
    fn moved(status: u16) bool {
        return status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
    }

    /// A metadata document's answer said it moved: fetch it there when
    /// discovery may follow, else record why not and take the next candidate.
    fn metadataMoved(a: *Auth, stage: Stage, location: ?[]const u8) Error!void {
        const fa = a.flow_arena.allocator();
        // The answer's own copy goes with it, so the next request's URL is
        // the flow's to keep.
        const given = try fa.dupe(u8, location orelse return a.refuseRedirect(stage, "", .malformed));
        switch (try discovery.redirect(fa, a.fetch_url, given, a.redirects, a.server_url)) {
            .to => |next| {
                a.redirects += 1;
                a.stage = stage;
                a.flow_key = a.newKey();
                a.fetch_url = next;
                a.client.fetch(a.flow_key, .get, next, null, "", &.{.{ .name = "accept", .value = "application/json" }}) catch return a.fetchCandidate(stage);
            },
            .refused => |why| try a.refuseRedirect(stage, given, why),
        }
    }

    /// Records a redirect discovery won't follow, with the address it named,
    /// and moves on to the next candidate.
    fn refuseRedirect(a: *Auth, stage: Stage, to: []const u8, why: discovery.RedirectRefusal) Error!void {
        const wa = a.flow_arena.allocator();
        const said = switch (why) {
            .another_origin => "another origin",
            .insecure => "plain HTTP, not HTTPS",
            .internal => "an internal address",
            .too_many => "more redirects than fx follows",
            .malformed => "no address fx can fetch",
        };
        a.discovery_refusal = .{ .redirect = why };
        a.refused_redirect = if (to.len == 0) try wa.dupe(u8, said) else try std.mem.concat(wa, u8, &.{ to, ": ", said });
        try a.fetchCandidate(stage);
    }

    fn onRefreshAnswer(a: *Auth, status: u16, body: []const u8) Error!void {
        const key = a.refresh_key;
        a.refresh_key = 0;
        const probing = a.refresh_probing;
        a.refresh_probing = false;
        if (probing) return if (a.client.serverPeer() == .private) a.sendRefresh() else a.refreshEnded(.failed);
        // The answer's tokens are read into a scratch arena that goes back
        // wiped as this returns: `storeTokens` keeps its own copies, so none
        // piles up in the sign-in's arena with each refresh.
        var scratch: std.heap.ArenaAllocator = .init(a.client.wipingAllocator());
        defer scratch.deinit();
        if (status == 200) if (oauth.parseToken(scratch.allocator(), body)) |token| {
            const rotated = token.refresh != null;
            // The server took the refresh token, so a refresh of it that got no answer used nothing up.
            a.refresh_unanswered = false;
            try a.storeTokens(token);
            try a.actions.append(a.gpa, .save);
            try a.stepGate(.{ .refreshed = if (rotated) .rotated else .ok });
            if (a.options.refresh_via_host) try a.actions.append(a.gpa, .refresh_ended);
            return;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        if (status == 0 and a.client.refusedError(key) != null and a.client.serverPeer() == .unknown) {
            a.refresh_probing = true;
            a.refresh_key = a.newKey();
            return a.client.fetch(a.refresh_key, .post, a.server_url, probe_body, "application/json", &.{.{ .name = "accept", .value = "application/json, text/event-stream" }}) catch a.refreshEnded(.failed);
        }
        // Status 0 is no answer: a timeout or a lost connection.
        if (status == 0 and a.client.refusedError(key) == null) a.refresh_unanswered = true;
        // An answer naming a refusal refuses the refresh token for good, and
        // the sign-in it asks for says why.
        const refusal = oauth.refreshRefusal(status, body);
        if (refusal) |r| a.refusal = .{ .status = r.status, .code = r.code, .resent = a.refresh_unanswered };
        try a.refreshEnded(if (refusal != null) .refused else .failed);
    }

    /// What a refresh needs comes from the sign-in that brought the tokens.
    fn keepCredential(a: *Auth, token: oauth.Token) Error!void {
        a.clearCredential();
        const ca = a.cred_arena.allocator();
        const reg = a.registrations[a.flow.flow_issuer - 1].?;
        const meta = a.meta.?;
        // check_alloc_literals: `ca` is `a.cred_arena.allocator()`, the credential's `std.heap.ArenaAllocator`.
        a.cred = .{
            .token_endpoint = try ca.dupe(u8, meta.token_endpoint),
            .revocation_endpoint = if (meta.revocation_endpoint) |r| try ca.dupe(u8, r) else null,
            .resource = try ca.dupe(u8, a.tokenResource()),
            // check_alloc_literals: `ca` is `a.cred_arena.allocator()`, the credential's `std.heap.ArenaAllocator`.
            .client = .{
                .id = try ca.dupe(u8, reg.client_id),
                .secret = if (reg.client_secret) |s| try ca.dupe(u8, s) else null,
                .method = oauth.chooseMethod(reg.method, reg.client_secret != null, meta.auth_methods),
            },
        };
        a.dropTokens();
        try a.storeTokens(token);
        // Not saved here: the host saves the sign-in's login once the server
        // has answered a request that carries it (`tests/tla/mcp_host/SignIn.tla`).
    }

    /// A refresh token that comes back replaces the one held; none
    /// keeps it.
    fn storeTokens(a: *Auth, token: oauth.Token) Allocator.Error!void {
        const access = try a.gpa.dupe(u8, token.access);
        errdefer wipeAndFree(a.gpa, access);
        const bearer = try std.mem.concat(a.gpa, u8, &.{ "Bearer ", token.access });
        errdefer wipeAndFree(a.gpa, bearer);
        const refresh: ?[]u8 = if (token.refresh) |r| try a.gpa.dupe(u8, r) else null;
        free(a.gpa, &a.access);
        free(a.gpa, &a.bearer);
        a.access = access;
        a.bearer = bearer;
        if (refresh) |r| {
            free(a.gpa, &a.refresh_token);
            a.refresh_token = r;
            a.refresh_unanswered = false;
        }
        // Refresh in the last 30 s, or the last half of a shorter-lived
        // token, so a short one isn't refreshed before every request.
        const lifetime_ms: ?i64 = if (token.expires_in) |s| @as(i64, @intCast(@min(s, std.math.maxInt(i32)))) * 1000 else null;
        a.expires_at_ms = if (lifetime_ms) |ms| a.now() +| ms else null;
        a.skew_ms = if (lifetime_ms) |ms| @min(30_000, @divTrunc(ms, 2)) else 30_000;
    }

    /// Forgets the login: its tokens, the refusal and the 401 that ended it,
    /// and that a sign-in was asked for, so with no login the next 401 asks
    /// for one again. A sign-out, a discarded login, and an issuer change
    /// all end the login this way.
    fn forgetLogin(a: *Auth) void {
        a.dropTokens();
        a.clearCredential();
        a.rejection_status = 0;
        a.refusal = null;
        a.announced = .none;
    }

    /// Forgets what a refresh and a revocation need, the client secret among
    /// it: the credential's arena goes back wiped, none of it kept to be
    /// written over (`RULES.md` S3).
    fn clearCredential(a: *Auth) void {
        a.cred = null;
        _ = a.cred_arena.reset(.free_all);
    }

    fn dropTokens(a: *Auth) void {
        free(a.gpa, &a.access);
        free(a.gpa, &a.bearer);
        free(a.gpa, &a.refresh_token);
        a.expires_at_ms = null;
        a.refresh_unanswered = false;
    }

    fn internIssuer(a: *Auth, issuer: []const u8) Error!u8 {
        for (a.issuers[0..a.issuer_count], 1..) |name, i| if (std.mem.eql(u8, name, issuer)) return @intCast(i);
        if (a.issuer_count == core.max_issuers) return error.TooManyIssuers;
        a.issuers[a.issuer_count] = try a.keep.allocator().dupe(u8, issuer);
        a.issuer_count += 1;
        return a.issuer_count;
    }

    /// POSTs to the authorization server; `basic` is client_secret_basic's
    /// header, if that is the method.
    fn post(a: *Auth, key: u64, url: []const u8, body: []const u8, content_type: []const u8, basic: ?[]const u8) http.Error!void {
        var headers: [2]std.http.Header = .{ .{ .name = "accept", .value = "application/json" }, undefined };
        var n: usize = 1;
        if (basic) |v| {
            headers[1] = .{ .name = "authorization", .value = v };
            n = 2;
        }
        try a.client.fetch(key, .post, url, body, content_type, headers[0..n]);
    }

    /// `post` as `client`, with client_secret_basic's header when that is its
    /// method. The header holds the client secret, so it is built in a
    /// scratch arena that goes back wiped once the request holds its own
    /// copy. False when the request could not be sent.
    fn postAsClient(a: *Auth, key: u64, url: []const u8, body: []const u8, content_type: []const u8, client: oauth.Client) Allocator.Error!bool {
        var scratch: std.heap.ArenaAllocator = .init(a.client.wipingAllocator());
        defer scratch.deinit();
        const basic = try oauth.basicAuthorization(scratch.allocator(), client);
        a.post(key, url, body, content_type, basic) catch return false;
        return true;
    }

    fn newKey(a: *Auth) u64 {
        a.next_key += 1;
        return a.next_key;
    }

    fn now(a: *const Auth) i64 {
        return std.Io.Clock.real.now(a.io).toMilliseconds();
    }
};

pub const Error = http.Error || std.Io.Writer.Error || error{ InvalidRedirect, TooManyIssuers };

fn free(gpa: Allocator, slot: *?[]u8) void {
    if (slot.*) |s| wipeAndFree(gpa, s);
    slot.* = null;
}

/// Zeroes a block that holds a token or its header before it goes back
/// (`RULES.md` S3).
fn wipeAndFree(gpa: Allocator, s: []u8) void {
    std.crypto.secureZero(u8, s);
    gpa.free(s);
}

test {
    std.testing.refAllDecls(Auth);
}

// Safe build modes overwrite every block `free` gives back, so the tests of
// `expectRefusalWiped` and `expectRefreshWiped` tell a wipe from that
// overwrite only in ReleaseFast and ReleaseSmall builds.

const refused_token = "SECRET_MARK-oauth-code";

/// A sign-in's token endpoint refuses its code with `answer`, which names
/// `refused_token`; every block the sign-in gave back must be wiped of it.
fn expectRefusalWiped(answer: []const u8) !void {
    const testing = std.testing;
    var scan: http.ReleaseScan = .{ .needle = refused_token };
    {
        var client: http.Client = undefined;
        try client.init(testing.io, scan.allocator(), .{ .url = "http://127.0.0.1:9/mcp" });
        defer client.deinit();
        var a: Auth = .init(testing.io, scan.allocator(), &client, "http://127.0.0.1:9/mcp", .{}, null);
        defer a.deinit();
        // The sign-in's redemption is on its way.
        a.flow.phase = .redeeming;
        a.stage = .token;
        a.flow_key = a.newKey();
        try testing.expect(try a.fetched(a.flow_key, 400, "application/json", null, null, answer));
        try testing.expectEqual(@as(usize, 1), a.actions.items.len);
        const failed = a.actions.items[0].sign_in_failed;
        try testing.expectEqual(Failure.redemption, failed.why);
        try testing.expectEqualStrings("invalid_grant: " ++ refused_token ++ " was refused", failed.message.?);
    }
    try scan.expectWiped();
}

test "a token endpoint's refusal that quotes the token gives back wiped every block that held it" {
    try expectRefusalWiped("{\"error\":\"invalid_grant\",\"error_description\":\"" ++ refused_token ++ " was refused\"}");
}

test "a token endpoint's refusal that quotes the token as escapes gives back wiped every block that held its decoded copy" {
    // Only the copy `tokenFailure` decodes holds the token's bytes.
    try expectRefusalWiped("{\"error\":\"invalid_grant\",\"error_description\":\"\\u0053ECRET_MARK-oauth-code was refused\"}");
}

const saved_secret = "SECRET_MARK-client-secret";
const saved_refresh = "SECRET_MARK-refresh-token";

/// Restores a credential that holds `secret` and `refresh` as written, sends
/// its refresh, and frees it all; every block given back must be wiped of
/// `needle`.
fn expectRefreshWiped(needle: []const u8, secret: []const u8, refresh: []const u8) !void {
    const testing = std.testing;
    var saved: [512]u8 = undefined;
    const text = try std.mem.print(&saved, "{{\"access\":\"at\",\"refresh\":\"{s}\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000," ++
        "\"token_endpoint\":\"http://127.0.0.1:9/token\",\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\"," ++
        "\"client_id\":\"c1\",\"client_secret\":\"{s}\",\"method\":\"client_secret_basic\"}}", .{ refresh, secret });
    var scan: http.ReleaseScan = .{ .needle = needle };
    {
        var client: http.Client = undefined;
        // No request may start, so the refresh waits for a slot and nothing
        // reaches the network.
        try client.init(testing.io, scan.allocator(), .{ .url = "http://127.0.0.1:9/mcp", .max_in_flight = 0 });
        defer client.deinit();
        var a: Auth = .init(testing.io, scan.allocator(), &client, "http://127.0.0.1:9/mcp", .{}, null);
        defer a.deinit();
        try testing.expect(try a.restore(text));
        try a.sendRefresh();
        try testing.expect(a.refresh_key != 0);
    }
    try scan.expectWiped();
}

test "a refresh gives back wiped every block that held the saved client secret" {
    try expectRefreshWiped(saved_secret, saved_secret, "rt");
}

test "a refresh gives back wiped every block that held the saved client secret, saved as escapes" {
    // Only the copies `restore` decodes hold the secret's bytes.
    try expectRefreshWiped(saved_secret, "\\u0053ECRET_MARK-client-secret", "rt");
}

test "a refresh gives back wiped every block that held the saved refresh token" {
    try expectRefreshWiped(saved_refresh, "s", saved_refresh);
}

test "a refresh gives back wiped every block that held the saved refresh token, saved as escapes" {
    try expectRefreshWiped(saved_refresh, "s", "\\u0053ECRET_MARK-refresh-token");
}

/// An `Auth` and its client, both on `scan`, whose requests wait for a slot
/// that never frees, so none reaches the network. It must not move once
/// started.
const HeldAuth = struct {
    client: http.Client = undefined,
    auth: Auth = undefined,

    fn start(h: *HeldAuth, scan: *http.HeldScan) !void {
        try h.client.init(std.testing.io, scan.allocator(), .{ .url = "http://127.0.0.1:9/mcp", .max_in_flight = 0 });
        h.auth = .init(std.testing.io, scan.allocator(), &h.client, "http://127.0.0.1:9/mcp", .{}, null);
    }

    fn stop(h: *HeldAuth) void {
        h.auth.deinit();
        h.client.deinit();
    }
};

/// A login `restore` takes, with `secret` as its client secret and `method`
/// as its way to send it.
fn heldLogin(buffer: []u8, secret: []const u8, method: []const u8) ![]const u8 {
    return std.mem.print(buffer, "{{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000," ++
        "\"token_endpoint\":\"http://127.0.0.1:9/token\",\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\"," ++
        "\"client_id\":\"c1\",\"client_secret\":\"{s}\",\"method\":\"{s}\"}}", .{ secret, method });
}

test "a refresh answer's tokens are held once, not again in the sign-in's arena" {
    const testing = std.testing;
    var scan: http.HeldScan = .{ .needle = "SECRET_MARK-rotated" };
    var h: HeldAuth = .{};
    try h.start(&scan);
    defer h.stop();
    var buffer: [512]u8 = undefined;
    try testing.expect(try h.auth.restore(try heldLogin(&buffer, "s", "none")));
    try h.auth.sendRefresh();
    // Written as escapes, so reading it decodes a copy of its own.
    try testing.expect(try h.auth.fetched(h.auth.refresh_key, 200, "application/json", null, null, "{\"access_token\":\"at2\",\"token_type\":\"Bearer\",\"refresh_token\":\"\\u0053ECRET_MARK-rotated\"}"));
    try testing.expectEqualStrings("SECRET_MARK-rotated", h.auth.refresh_token.?);
    try testing.expectEqual(@as(usize, 1), scan.holding());
}

test "a refresh's client_secret_basic header is held by its request alone" {
    const testing = std.testing;
    var encoded: [64]u8 = undefined;
    var scan: http.HeldScan = .{ .needle = std.base64.standard.Encoder.encode(&encoded, "c1:SECRET_MARK-basic") };
    var h: HeldAuth = .{};
    try h.start(&scan);
    defer h.stop();
    var buffer: [512]u8 = undefined;
    try testing.expect(try h.auth.restore(try heldLogin(&buffer, "SECRET_MARK-basic", "client_secret_basic")));
    try h.auth.sendRefresh();
    try testing.expect(h.auth.refresh_key != 0);
    // The request that waits for its slot keeps its own copy.
    try testing.expectEqual(@as(usize, 1), scan.holding());
}

test "a sign-in's token answer leaves its tokens held once, not again in the sign-in's arena" {
    const testing = std.testing;
    var scan: http.HeldScan = .{ .needle = "SECRET_MARK-redeemed" };
    var h: HeldAuth = .{};
    try h.start(&scan);
    defer h.stop();
    const a = &h.auth;
    const issuer = try a.internIssuer("https://as.example");
    a.flow.flow_issuer = issuer;
    a.registrations[issuer - 1] = .{ .client_id = "c1" };
    a.prm = .{ .resource = "http://127.0.0.1:9/mcp", .issuer = "https://as.example", .scopes = null };
    a.meta = .{
        .issuer = "https://as.example",
        .authorization_endpoint = "https://as.example/authorize",
        .token_endpoint = "https://as.example/token",
        .registration_endpoint = null,
        .revocation_endpoint = null,
        .iss_supported = false,
        .cimd_supported = false,
        .auth_methods = null,
        .scopes = null,
    };
    // The sign-in's redemption is on its way.
    a.flow.phase = .redeeming;
    a.stage = .token;
    a.flow_key = a.newKey();
    // Written as escapes, so reading it decodes a copy of its own.
    try testing.expect(try a.fetched(a.flow_key, 200, "application/json", null, null, "{\"access_token\":\"at2\",\"token_type\":\"Bearer\",\"refresh_token\":\"\\u0053ECRET_MARK-redeemed\"}"));
    try testing.expectEqualStrings("SECRET_MARK-redeemed", a.refresh_token.?);
    try testing.expectEqual(@as(usize, 1), scan.holding());
}

test "a sign-out, and a login restored over another, give back the client secret they held" {
    const testing = std.testing;
    var scan: http.HeldScan = .{ .needle = "SECRET_MARK-cred" };
    var h: HeldAuth = .{};
    try h.start(&scan);
    defer h.stop();
    var buffer: [512]u8 = undefined;
    try testing.expect(try h.auth.restore(try heldLogin(&buffer, "SECRET_MARK-cred", "client_secret_post")));
    try testing.expectEqual(@as(usize, 1), scan.holding());
    // A login with no secret and shorter fields, which would not write over
    // the old secret in a block kept for it.
    try testing.expect(try h.auth.restore("{\"access\":\"at\",\"refresh\":\"rt\",\"token_endpoint\":\"http://127.0.0.1:9/t\",\"revocation_endpoint\":null," ++
        "\"resource\":\"http://127.0.0.1:9/m\",\"client_id\":\"c\",\"client_secret\":null,\"method\":\"none\"}"));
    try testing.expectEqual(@as(usize, 0), scan.holding());
    try testing.expect(try h.auth.restore(try heldLogin(&buffer, "SECRET_MARK-cred", "client_secret_post")));
    try h.auth.signOut();
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

test "the next sign-in gives back the last one's refusal, which quotes its code" {
    const testing = std.testing;
    var scan: http.HeldScan = .{ .needle = refused_token };
    var h: HeldAuth = .{};
    try h.start(&scan);
    defer h.stop();
    const a = &h.auth;
    // The sign-in's earlier data, such as discovery's URLs, comes first in
    // its arena, so the next sign-in's first copies would not write over the
    // refusal in a block kept for them.
    _ = try a.flow_arena.allocator().alloc(u8, 256);
    a.flow.phase = .redeeming;
    a.stage = .token;
    a.flow_key = a.newKey();
    try testing.expect(try a.fetched(a.flow_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\",\"error_description\":\"" ++ refused_token ++ " was refused\"}"));
    try testing.expect(scan.holding() > 0);
    try a.signIn("http://127.0.0.1:9/callback");
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

const stored_access = "SECRET_MARK-access-token";

/// Stores tokens whose access token is `stored_access` while the allocation
/// at `fails_at` (0 for the access token's copy) of `storeTokens` fails;
/// every block it gave back must be wiped of the token.
fn expectStoreFailureWiped(fails_at: usize) !void {
    const testing = std.testing;
    var scan: http.ReleaseScan = .{ .needle = stored_access };
    {
        var client: http.Client = undefined;
        try client.init(testing.io, scan.allocator(), .{ .url = "http://127.0.0.1:9/mcp" });
        defer client.deinit();
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{});
        var a: Auth = .init(testing.io, failing.allocator(), &client, "http://127.0.0.1:9/mcp", .{}, null);
        defer a.deinit();
        failing.fail_index = failing.alloc_index + fails_at;
        try testing.expectError(error.OutOfMemory, a.storeTokens(.{ .access = stored_access, .refresh = "rt", .expires_in = null }));
        try testing.expectEqual(@as(?[]u8, null), a.access);
        try testing.expectEqual(@as(?[]u8, null), a.bearer);
    }
    try scan.expectWiped();
}

test "tokens that fail to store for memory at the Bearer header give back the access token wiped" {
    try expectStoreFailureWiped(1);
}

test "tokens that fail to store for memory at the refresh token give back the access token and Bearer header wiped" {
    try expectStoreFailureWiped(2);
}

test "a saved credential comes back whole: requests carry its token, and it saves the same" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer a.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(!try a.save(&out.writer));
    // Unreadable or incomplete: ignored.
    try std.testing.expect(!try a.restore("not json"));
    try std.testing.expect(!try a.restore("{\"access\":\"at\"}"));
    try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
    const fields = ",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\",\"revocation_endpoint\":\"https://as/revoke\"," ++
        "\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    // Whole, but with a token that would break its header: ignored too.
    try std.testing.expect(!try a.restore("{\"access\":\"at\\r\\n1\",\"refresh\":\"rt\"" ++ fields));
    try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
    try testing.expect(!try a.save(&out.writer));
    // A JSON escape in the token is read as what it stands for.
    try std.testing.expect(try a.restore("{\"access\":\"at\\/1\",\"refresh\":\"rt\"" ++ fields));
    try testing.expectEqualStrings("Bearer at/1", a.authorization(a.gate.gen).?);
    try testing.expect(a.gate.refreshable);
    try testing.expect(try a.save(&out.writer));
    const none = ",\"scope\":[],\"step_up\":[]}";
    try testing.expectEqualStrings("{\"access\":\"at/1\",\"refresh\":\"rt\"" ++ fields[0 .. fields.len - 1] ++ none, out.written());
    // The scopes granted and those a step-up owes come back in the flow,
    // for the next sign-in, and are saved again.
    const scoped = "{\"access\":\"at2\",\"refresh\":\"rt\"" ++ fields[0 .. fields.len - 1] ++ ",\"scope\":[\"a\",\"b\"],\"step_up\":[\"c\"]}";
    try std.testing.expect(try a.restore(scoped));
    try testing.expectEqual(try a.scopeBits("a b"), a.flow.granted);
    try testing.expectEqual(try a.scopeBits("c"), a.flow.challenge);
    out.clearRetainingCapacity();
    try testing.expect(try a.save(&out.writer));
    try testing.expectEqualStrings(scoped, out.written());
}

test "a refresh the host decides waits for it, and ends however it does: replaced, signed out of, answered, refused, or failed" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{{\"access\":\"{s}\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}";
    var buffer: [512]u8 = undefined;
    const actions = &a.actions.items;
    for ([_]enum { replaced, signed_out, answered, refused, refused_200, failed_200, failed_429 }{ .replaced, .signed_out, .answered, .refused, .refused_200, .failed_200, .failed_429 }) |case| {
        try std.testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{"at1"})));
        try a.beforeSend(1);
        a.actions.clearRetainingCapacity();
        // The server rejects the token: the refresh waits, and nothing goes out.
        _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = "" } });
        try testing.expectEqual(@as(usize, 1), actions.len);
        try testing.expect(actions.*[0] == .refresh_due);
        try testing.expectEqual(@as(u64, 0), a.refresh_key);
        a.actions.clearRetainingCapacity();
        switch (case) {
            // Another process saved a newer one: the request goes again
            // with it, and the refresh is over.
            .replaced => {
                try std.testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{"at2"})));
                try testing.expectEqual(@as(usize, 2), actions.len);
                try testing.expect(actions.*[0] == .post and actions.*[0].post.key == 1);
                try testing.expect(actions.*[1] == .refresh_ended);
                try testing.expectEqualStrings("Bearer at2", a.authorization(actions.*[0].post.token).?);
            },
            .signed_out => {
                try a.signOut();
                try testing.expect(actions.*[actions.len - 1] == .refresh_ended);
                try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
            },
            // The host sent it, and the token endpoint answered: saved, the
            // request goes again, and the refresh is over.
            .answered => {
                a.refresh_due = false;
                a.refresh_key = a.newKey();
                _ = try a.fetched(a.refresh_key, 200, "application/json", null, null, "{\"access_token\":\"at3\",\"token_type\":\"Bearer\",\"refresh_token\":\"rt3\",\"expires_in\":3600}");
                try testing.expectEqual(@as(usize, 3), actions.len);
                try testing.expect(actions.*[0] == .save);
                try testing.expect(actions.*[1] == .post and actions.*[1].post.key == 1);
                try testing.expect(actions.*[2] == .refresh_ended);
                try testing.expectEqualStrings("Bearer at3", a.authorization(actions.*[1].post.token).?);
            },
            // Refused: the tokens go, and the refresh is over all the same.
            .refused => {
                a.refresh_due = false;
                a.refresh_key = a.newKey();
                _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
                try testing.expect(actions.*[0] == .save);
                try testing.expect(actions.*[actions.len - 1] == .refresh_ended);
                try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
            },
            // Slack refuses with HTTP 200 and ok:false: refused all the same,
            // so the dead refresh token is never sent again.
            .refused_200 => {
                a.refresh_due = false;
                a.refresh_key = a.newKey();
                _ = try a.fetched(a.refresh_key, 200, "application/json", null, null, "{\"ok\":false,\"error\":\"invalid_refresh_token\"}");
                try testing.expect(actions.*[0] == .save);
                try testing.expect(actions.*[actions.len - 1] == .refresh_ended);
                try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
                try testing.expectEqual(@as(?[]u8, null), a.refresh_token);
            },
            // Slack's temporary errors come with HTTP 200 too, and may pass
            // later: the tokens stay, and nothing is saved.
            .failed_200 => {
                a.refresh_due = false;
                a.refresh_key = a.newKey();
                _ = try a.fetched(a.refresh_key, 200, "application/json", null, null, "{\"ok\":false,\"error\":\"internal_error\"}");
                for (actions.*) |x| try testing.expect(x != .save);
                try testing.expect(actions.*[actions.len - 1] == .refresh_ended);
                try testing.expectEqualStrings("rt", a.refresh_token.?);
            },
            // A 429 may pass later: the tokens stay, and nothing is saved.
            .failed_429 => {
                a.refresh_due = false;
                a.refresh_key = a.newKey();
                _ = try a.fetched(a.refresh_key, 429, "application/json", null, null, "{\"error\":\"slow_down\"}");
                for (actions.*) |x| try testing.expect(x != .save);
                try testing.expect(actions.*[actions.len - 1] == .refresh_ended);
                try testing.expectEqualStrings("rt", a.refresh_token.?);
            },
        }
        if (case != .signed_out) _ = try a.ended(1, .answered);
        // An answer that comes too late sends nothing.
        a.actions.clearRetainingCapacity();
        try a.refreshNow();
        try testing.expectEqual(@as(u64, 0), a.refresh_key);
        try testing.expectEqual(@as(usize, 0), actions.len);
    }
}

test "a refresh on its way ends when a sign-in or sign-out replaces it, and a late answer to it keeps the login that replaced it" {
    const testing = std.testing;
    var client: http.Client = undefined;
    // No request may start, so the refresh waits for a slot and nothing reaches the network.
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp", .max_in_flight = 0 });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{{\"access\":\"{s}\",\"refresh\":\"rt-{s}\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}";
    var buffer: [512]u8 = undefined;
    const actions = &a.actions.items;
    const Replacement = enum { restored, signed_out, discarded };
    const Answer = enum { tokens, refusal };
    var key: u64 = 0;
    for ([_]Replacement{ .restored, .signed_out, .discarded }) |replacement| for ([_]Answer{ .tokens, .refusal }) |answer| {
        key += 1;
        try testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{ "at1", "at1" })));
        try a.beforeSend(key);
        _ = try a.ended(key, .{ .rejected = .{ .status = 401, .challenge = "" } });
        // The host sends the refresh, and it is on its way.
        try a.refreshNow();
        const sent = a.refresh_key;
        try testing.expect(sent != 0);
        a.actions.clearRetainingCapacity();
        switch (replacement) {
            .restored => try testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{ "at2", "at2" }))),
            .signed_out => try a.signOut(),
            .discarded => try a.discardLogin(),
        }
        // The refresh is over, and the host hears so (`tests/tla/mcp/AuthGate.tla` SignedIn, SignOut).
        try testing.expectEqual(@as(u64, 0), a.refresh_key);
        var ended_count: usize = 0;
        for (actions.*) |x| ended_count += @intFromBool(x == .refresh_ended);
        try testing.expectEqual(@as(usize, 1), ended_count);

        // Its answer comes anyway: it changes no token, saves nothing, and names no refusal.
        a.actions.clearRetainingCapacity();
        switch (answer) {
            .tokens => _ = try a.fetched(sent, 200, "application/json", null, null, "{\"access_token\":\"at3\",\"token_type\":\"Bearer\",\"refresh_token\":\"rt-at3\",\"expires_in\":3600}"),
            .refusal => _ = try a.fetched(sent, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}"),
        }
        try testing.expectEqual(@as(usize, 0), actions.len);
        try testing.expectEqual(@as(?oauth.Refusal, null), a.lastRefusal());
        switch (replacement) {
            .restored => {
                try testing.expectEqualStrings("Bearer at2", a.authorization(a.gate.gen).?);
                try testing.expectEqualStrings("rt-at2", a.refresh_token.?);
                _ = try a.ended(key, .answered);
            },
            .signed_out, .discarded => {
                try testing.expectEqual(@as(?[]u8, null), a.access);
                try testing.expectEqual(@as(?[]u8, null), a.refresh_token);
            },
        }
        a.actions.clearRetainingCapacity();
    };
}

test "a refused refresh asks for a sign-in naming the refusal, and so does a login taken since when it is refused too" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{{\"access\":\"{s}\",\"refresh\":\"rt-{s}\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}";
    var buffer: [512]u8 = undefined;
    const actions = &a.actions.items;
    // Its own login, then one another process saved, taken in its place.
    for ([_][]const u8{ "at1", "at2" }, [_]u16{ 400, 401 }, [_][]const u8{ "invalid_grant", "invalid_client" }, 0..) |access, status, code, k| {
        try testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{ access, access })));
        try testing.expectEqual(@as(?oauth.Refusal, null), a.refusal);
        const key: u64 = 10 + k;
        try a.beforeSend(key);
        _ = try a.ended(key, .{ .rejected = .{ .status = 401, .challenge = "" } });
        a.actions.clearRetainingCapacity();
        a.refresh_due = false;
        a.refresh_key = a.newKey();
        var answer: [160]u8 = undefined;
        // The description names a token; only the code and status go on.
        _ = try a.fetched(a.refresh_key, status, "application/json", null, null, try std.mem.print(&answer, "{{\"error\":\"{s}\",\"error_description\":\"rt-{s} was used\"}}", .{ code, access }));
        var asked: usize = 0;
        for (actions.*) |x| if (x == .needs_sign_in) {
            asked += 1;
            try testing.expect(!x.needs_sign_in.step_up);
            const refused = x.needs_sign_in.refused orelse return error.TestUnexpectedResult;
            try testing.expectEqual(status, refused.status);
            try testing.expectEqualStrings(code, refused.code);
        };
        try testing.expectEqual(@as(usize, 1), asked);
        try testing.expectEqual(@as(?[]u8, null), a.access);
    }
}

test "a refused refresh says whether its token went out before in a refresh that got no answer" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{\"access\":\"at1\",\"refresh\":\"rt-1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    for ([_]bool{ false, true }) |unanswered_first| {
        try testing.expect(try a.restore(saved));
        if (unanswered_first) {
            // No answer, as a timeout ends it: the tokens stay, and the same refresh token goes out again.
            a.refresh_key = a.newKey();
            _ = try a.fetched(a.refresh_key, 0, "", null, null, "");
            try testing.expect(a.refresh_token != null);
        }
        a.refresh_key = a.newKey();
        _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
        const refused = a.lastRefusal() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(unanswered_first, refused.resent);
        // The dropped tokens take the fact with them.
        try testing.expect(!a.refresh_unanswered);
    }
}

test "a refresh answered with a new access token, but no new refresh token, ends the unanswered refresh before it" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{\"access\":\"at1\",\"refresh\":\"rt-1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    try testing.expect(try a.restore(saved));
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 0, "", null, null, "");
    try testing.expect(a.refresh_unanswered);
    // The server took the same refresh token again (RFC 6749 lets it keep it): the refresh with no answer
    // didn't use it up, so a later refusal of it says nothing about that one.
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 200, "application/json", null, null, "{\"access_token\":\"at2\",\"token_type\":\"Bearer\",\"expires_in\":3600}");
    try testing.expectEqualStrings("rt-1", a.refresh_token.?);
    try testing.expect(!a.refresh_unanswered);
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
    try testing.expect(!(a.lastRefusal() orelse return error.TestUnexpectedResult).resent);
}

test "a sign-out, or a discarded login, forgets the refused refresh before it" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{\"access\":\"at1\",\"refresh\":\"rt-1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    for ([_]bool{ false, true }) |discard| {
        try testing.expect(try a.restore(saved));
        // The refresh is refused while no request waits for it, so no sign-in was asked for with its reason.
        a.refresh_key = a.newKey();
        _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
        try testing.expect(a.lastRefusal() != null);
        if (discard) try a.discardLogin() else try a.signOut();
        try testing.expectEqual(@as(?oauth.Refusal, null), a.lastRefusal());
        // A 401 after it, to a request that carried no login, asks for a sign-in with no refusal named.
        a.actions.clearRetainingCapacity();
        try a.announce(false);
        const asked = neededSignIn(&a) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(?oauth.Refusal, null), asked.refused);
    }
}

test "a sign-in at a new authorization server forgets the refused refresh and the 401 of the login before it" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true, .client_id = "c1" }, null);
    defer a.deinit();
    const saved = "{\"access\":\"at1\",\"refresh\":\"rt-1\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    try testing.expect(try a.restore(saved));
    // The server refuses the token, and the authorization server then refuses its refresh.
    try a.beforeSend(1);
    _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\"" } });
    a.refresh_due = false;
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
    try testing.expect(a.lastRefusal() != null);
    try testing.expect(a.rejection_status != 0);
    // The login came from one authorization server; the next sign-in finds another, so the old tokens go.
    const old = try a.internIssuer("https://as-old.example");
    const new = try a.internIssuer("https://as-new.example");
    a.flow.token_issuer = old;
    a.flow.phase = .discovering;
    a.prm = .{ .resource = "http://127.0.0.1:9/mcp", .issuer = "https://as-new.example", .scopes = null };
    a.meta = .{
        .issuer = "https://as-new.example",
        .authorization_endpoint = "https://as-new.example/authorize",
        .token_endpoint = "https://as-new.example/token",
        .registration_endpoint = null,
        .revocation_endpoint = null,
        .iss_supported = false,
        .cimd_supported = false,
        .auth_methods = null,
        .scopes = null,
    };
    try a.stepFlow(.{ .discovered = .{ .issuer = new, .scopes = 0 } });
    try testing.expectEqual(@as(u8, 0), a.flow.token_issuer);
    try testing.expectEqual(@as(?oauth.Refusal, null), a.lastRefusal());
    try testing.expectEqual(@as(?Rejected, null), a.rejection());
    // A 401 after it, to a request that carried no login, asks for a sign-in with no refusal named.
    a.actions.clearRetainingCapacity();
    try a.announce(false);
    const asked = neededSignIn(&a) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?oauth.Refusal, null), asked.refused);
    try testing.expectEqual(@as(?Rejected, null), asked.rejected);
}

test "a saved skew or expiry at the edge of i64 saturates the expiry check instead of overflowing" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const saved = "{{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":{d},\"skew_ms\":{d},\"token_endpoint\":\"http://127.0.0.1:9/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}";
    const now = a.now();
    const hour: i64 = 3_600_000;
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const cases = [_]struct { expires_at_ms: i64, skew_ms: i64, due: bool }{
        // The skew is added to the clock. At the top of i64 the sum saturates,
        // so every expiry is within it and the login is due.
        .{ .expires_at_ms = now + hour, .skew_ms = max, .due = true },
        .{ .expires_at_ms = now + hour, .skew_ms = max - 1, .due = true },
        .{ .expires_at_ms = max, .skew_ms = max, .due = true },
        .{ .expires_at_ms = 0, .skew_ms = max, .due = true },
        // An expiry at the bottom of i64 is out of range and reads as expired,
        // whatever the skew.
        .{ .expires_at_ms = min, .skew_ms = min, .due = true },
        .{ .expires_at_ms = min, .skew_ms = -1, .due = true },
        .{ .expires_at_ms = min, .skew_ms = 0, .due = true },
        // A negative skew is no window before the expiry: a login that
        // expires later reads as live.
        .{ .expires_at_ms = now + hour, .skew_ms = min, .due = false },
        .{ .expires_at_ms = now + hour, .skew_ms = -1, .due = false },
        // An ordinary skew, and an expiry at the top of i64 that it cannot reach.
        .{ .expires_at_ms = now + hour, .skew_ms = 30_000, .due = false },
        .{ .expires_at_ms = now - hour, .skew_ms = 30_000, .due = true },
        .{ .expires_at_ms = max, .skew_ms = 30_000, .due = false },
    };
    var buffer: [512]u8 = undefined;
    for (cases, 1..) |case, key| {
        try testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{ case.expires_at_ms, case.skew_ms })));
        a.actions.clearRetainingCapacity();
        try a.beforeSend(key);
        // A login that is due waits for the host's refresh; one that is live goes out.
        try testing.expect(a.actions.items.len > 0);
        try testing.expectEqual(case.due, a.actions.items[0] == .refresh_due);
    }
}

test "a request a sign-in is needed for gives up only after the sign-in is announced" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer a.deinit();
    // No login: the server's 401 leaves nothing to refresh.
    try a.beforeSend(1);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = "" } });
    const actions = a.actions.items;
    var announced: ?usize = null;
    var gave_up: ?usize = null;
    for (actions, 0..) |x, i| switch (x) {
        .needs_sign_in => announced = announced orelse i,
        .give_up => |g| if (g.key == 1 and g.why == .needs_sign_in) {
            gave_up = gave_up orelse i;
        },
        else => {},
    };
    try testing.expect(announced.? < gave_up.?);
}

const unrefreshable_login = "{\"access\":\"at\",\"refresh\":null,\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\",\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\",\"scope\":[\"a\"],\"step_up\":[]}";

fn neededSignIn(a: *Auth) ?@FieldType(Action, "needs_sign_in") {
    for (a.actions.items) |x| if (x == .needs_sign_in) return x.needs_sign_in;
    return null;
}

test "a 401 to a token fx sent is kept with the server's words; one to a request with no token is not" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer a.deinit();
    try testing.expect(try a.restore(unrefreshable_login));
    try a.beforeSend(1);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\", error_description=\"No authorization provided\", resource_metadata=\"https://x.example/prm\"" } });
    const refused = neededSignIn(&a).?;
    try testing.expect(!refused.step_up);
    try testing.expectEqual(@as(?oauth.Refusal, null), refused.refused);
    try testing.expectEqual(@as(u16, 401), refused.rejected.?.status);
    try testing.expectEqualStrings("invalid_token", refused.rejected.?.code.?);
    try testing.expectEqualStrings("No authorization provided", refused.rejected.?.description.?);

    // A challenge that names nothing still says the token was refused.
    try testing.expect(try a.restore(unrefreshable_login));
    try a.beforeSend(2);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(2, .{ .rejected = .{ .status = 401, .challenge = "" } });
    const bare = neededSignIn(&a).?.rejected.?;
    try testing.expectEqual(@as(?[]const u8, null), bare.code);
    try testing.expectEqual(@as(?[]const u8, null), bare.description);

    // The server's words are cut at the bounds, never inside a character.
    try testing.expect(try a.restore(unrefreshable_login));
    try a.beforeSend(3);
    a.actions.clearRetainingCapacity();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "Bearer error=\"");
    try long.appendNTimes(testing.allocator, 'e', 100);
    try long.appendSlice(testing.allocator, "\", error_description=\"");
    for (0..300) |_| try long.appendSlice(testing.allocator, "é");
    try long.append(testing.allocator, '"');
    _ = try a.ended(3, .{ .rejected = .{ .status = 401, .challenge = long.items } });
    const cut = neededSignIn(&a).?.rejected.?;
    try testing.expectEqual(@as(usize, discovery.max_error_bytes), cut.code.?.len);
    try testing.expect(cut.description.?.len <= discovery.max_description_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(cut.description.?));

    // A request that went out with no token is the lack of a login, not a refusal.
    var none: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer none.deinit();
    try none.beforeSend(1);
    none.actions.clearRetainingCapacity();
    _ = try none.ended(1, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\", error_description=\"No authorization provided\"" } });
    try testing.expectEqual(@as(?Rejected, null), neededSignIn(&none).?.rejected);
}

test "a late 401 for a token a new login replaced is not a refusal of the new login" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer a.deinit();
    const refused = "Bearer error=\"invalid_token\", error_description=\"No authorization provided\"";
    try testing.expect(try a.restore(unrefreshable_login));
    try a.beforeSend(1);
    // A new login comes while request 1 is out with the old token.
    try testing.expect(try a.restore(unrefreshable_login));
    a.actions.clearRetainingCapacity();
    _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = refused } });
    try testing.expectEqual(@as(?Rejected, null), a.rejection());

    // A 401 to a request sent with the new token is the server's answer to it.
    try a.beforeSend(2);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(2, .{ .rejected = .{ .status = 401, .challenge = refused } });
    try testing.expectEqual(@as(u16, 401), a.rejection().?.status);
}

test "a refused refresh keeps its own reason, a server's acceptance clears the refusal, and discarding a login saves nothing" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const refreshable = "{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\",\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\",\"scope\":[\"a\"],\"step_up\":[]}";
    try testing.expect(try a.restore(refreshable));
    try a.beforeSend(1);
    _ = try a.ended(1, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\"" } });
    // The host sends the refresh, and the authorization server refuses it for good.
    a.actions.clearRetainingCapacity();
    a.refresh_due = false;
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
    const refresh_refused = neededSignIn(&a).?;
    try testing.expectEqualStrings("invalid_grant", refresh_refused.refused.?.code);
    // The refusal that ended the login says more than the token it would have replaced.
    try testing.expectEqual(@as(?Rejected, null), refresh_refused.rejected);

    // A server that takes a request clears what an earlier one was refused for.
    try testing.expect(try a.restore(unrefreshable_login));
    try a.beforeSend(2);
    _ = try a.ended(2, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\"" } });
    try testing.expect(a.rejection() != null);
    try a.beforeSend(3);
    _ = try a.ended(3, .answered);
    try testing.expectEqual(@as(?Rejected, null), a.rejection());

    // Discarding the tokens a sign-in brought saves nothing and revokes nothing: the saved login stays.
    try testing.expect(try a.restore(unrefreshable_login));
    a.actions.clearRetainingCapacity();
    try a.discardLogin();
    for (a.actions.items) |x| try testing.expect(x != .save);
    try testing.expectEqual(@as(?[]u8, null), a.access);
    try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
}

test "a step-up is saved with the login, so a sign-in in a new process asks for it with the scopes held" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer a.deinit();
    const login = "{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\",\"scope\":[\"a\"],\"step_up\":[]}";
    try std.testing.expect(try a.restore(login));
    try a.beforeSend(1);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(1, .{ .rejected = .{ .status = 403, .challenge = "Bearer error=\"insufficient_scope\", scope=\"b\"" } });
    var saves: usize = 0;
    for (a.actions.items) |x| saves += @intFromBool(x == .save);
    try testing.expectEqual(@as(usize, 1), saves);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try a.save(&out.writer));

    var b: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{}, null);
    defer b.deinit();
    try std.testing.expect(try b.restore(out.written()));
    try testing.expectEqual(try b.scopeBits("a"), b.flow.granted);
    try testing.expectEqual(try b.scopeBits("b"), b.flow.challenge);
    var step: core.FlowOutput = .{};
    b.flow.step(.sign_in, &step);
    try testing.expectEqual(try b.scopeBits("a b"), b.flow.flow_scopes);
}

test "a login that asked for more scopes and then drops asks for a sign-in again, naming the drop, once" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const login = "{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\",\"scope\":[\"a\"],\"step_up\":[]}";
    try testing.expect(try a.restore(login));
    try a.beforeSend(1);
    a.actions.clearRetainingCapacity();
    _ = try a.ended(1, .{ .rejected = .{ .status = 403, .challenge = "Bearer error=\"insufficient_scope\", scope=\"b\"" } });
    try testing.expect((neededSignIn(&a) orelse return error.TestUnexpectedResult).step_up);
    // The login still works for what it had. Then its token stops working, and the refresh is refused.
    a.actions.clearRetainingCapacity();
    try a.beforeSend(2);
    _ = try a.ended(2, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\"" } });
    a.refresh_due = false;
    a.refresh_key = a.newKey();
    _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
    const dropped = neededSignIn(&a) orelse return error.TestUnexpectedResult;
    try testing.expect(!dropped.step_up);
    try testing.expectEqualStrings("invalid_grant", (dropped.refused orelse return error.TestUnexpectedResult).code);
    // The drop is said once: a request after it asks for nothing more, and nor does another step-up.
    a.actions.clearRetainingCapacity();
    try a.announce(false);
    try a.announce(true);
    try testing.expect(neededSignIn(&a) == null);
}

test "a sign-out, or a discarded login, after a drop asks for a sign-in again at the next 401" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:9/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "http://127.0.0.1:9/mcp", .{ .refresh_via_host = true }, null);
    defer a.deinit();
    const login = "{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":4102444800000,\"skew_ms\":30000,\"token_endpoint\":\"https://as/token\"," ++
        "\"revocation_endpoint\":null,\"resource\":\"http://127.0.0.1:9/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}";
    var key: u64 = 0;
    for ([_]bool{ false, true }) |discard| {
        try testing.expect(try a.restore(login));
        // The token stops working and its refresh is refused: the drop asks for a sign-in.
        key += 1;
        try a.beforeSend(key);
        a.actions.clearRetainingCapacity();
        _ = try a.ended(key, .{ .rejected = .{ .status = 401, .challenge = "Bearer error=\"invalid_token\"" } });
        a.refresh_due = false;
        a.refresh_key = a.newKey();
        _ = try a.fetched(a.refresh_key, 400, "application/json", null, null, "{\"error\":\"invalid_grant\"}");
        try testing.expect(neededSignIn(&a) != null);
        if (discard) try a.discardLogin() else try a.signOut();
        // The next request goes out with no login, and its 401 asks for a sign-in again.
        a.actions.clearRetainingCapacity();
        key += 1;
        try a.beforeSend(key);
        _ = try a.ended(key, .{ .rejected = .{ .status = 401, .challenge = "Bearer" } });
        const asked = neededSignIn(&a) orelse return error.TestUnexpectedResult;
        try testing.expect(!asked.step_up);
        try testing.expectEqual(@as(?oauth.Refusal, null), asked.refused);
    }
}

test "a saved credential whose endpoints discovery may not reach is ignored" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "https://mcp.example.com/mcp" });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "https://mcp.example.com/mcp", .{}, null);
    defer a.deinit();
    const saved = "{{\"access\":\"at\",\"refresh\":\"rt\",\"expires_at_ms\":0,\"skew_ms\":30000,\"token_endpoint\":\"{s}\",\"revocation_endpoint\":{s},\"resource\":\"https://mcp.example.com/mcp\",\"client_id\":\"c1\",\"client_secret\":null,\"method\":\"none\"}}";
    var buffer: [512]u8 = undefined;
    for ([_][2][]const u8{
        .{ "https://0.0.0.0:1/token", "null" },
        .{ "https://10.0.0.5/token", "null" },
        .{ "http://localhost:9/token", "null" },
        .{ "http://auth.example.com/token", "null" },
        .{ "https://auth.example.com/token", "\"https://169.254.169.254/revoke\"" },
    }) |case| {
        try std.testing.expect(!try a.restore(try std.mem.print(&buffer, saved, .{ case[0], case[1] })));
        try testing.expectEqual(@as(?[]const u8, null), a.authorization(a.gate.gen));
    }
    try std.testing.expect(try a.restore(try std.mem.print(&buffer, saved, .{ "https://auth.example.com/token", "\"https://auth.example.com/revoke\"" })));
    try testing.expectEqualStrings("Bearer at", a.authorization(a.gate.gen).?);
    // An ignored one after it leaves it whole, its endpoints included.
    try std.testing.expect(!try a.restore(try std.mem.print(&buffer, saved, .{ "https://0.0.0.0:1/tokenxxxxxx", "null" })));
    try testing.expectEqualStrings("Bearer at", a.authorization(a.gate.gen).?);
    try testing.expectEqualStrings("https://auth.example.com/token", a.cred.?.token_endpoint);
    try testing.expectEqualStrings("https://auth.example.com/revoke", a.cred.?.revocation_endpoint.?);
}

// ---- Discovery redirects ----

/// How long a test waits for an answer before it fails (`RULES.md` R7.3).
const answer_wait_ms = 5_000;

/// One answer a fake server gives to the request for `target`.
const Route = struct {
    target: []const u8,
    status: []const u8,
    /// Header lines, each ending in CRLF.
    headers: []const u8 = "",
    body: []const u8 = "",
};

/// The targets a fake server was asked for, in the order it answered them.
const Asked = struct {
    targets: [8][96]u8 = undefined,
    lens: [8]usize = @splat(0),
    count: std.atomic.Value(u8) = .init(0),

    fn seen(s: *const Asked) usize {
        return s.count.load(.monotonic);
    }

    fn at(s: *const Asked, i: usize) []const u8 {
        return s.targets[i][0..s.lens[i]];
    }

    /// Prints the targets answered so far, for a test that has to say why it
    /// failed.
    fn print(s: *const Asked) void {
        std.debug.print("asked for {d} targets\n", .{s.seen()});
        for (0..s.seen()) |i| std.debug.print("  {s}\n", .{s.at(i)});
    }

    fn record(s: *Asked, target: []const u8) []const u8 {
        const i = s.count.load(.monotonic);
        if (i >= s.targets.len) return target[0..0];
        s.lens[i] = @min(target.len, s.targets[i].len);
        @memcpy(s.targets[i][0..s.lens[i]], target[0..s.lens[i]]);
        s.count.store(i + 1, .monotonic);
        return s.at(i);
    }
};

/// Reads one request's head on `r` and records its target in `asked`.
fn readTarget(r: *Io.Reader, asked: *Asked) ![]const u8 {
    const line = try r.takeDelimiterInclusive('\n');
    const head = std.mem.trimEnd(u8, line, "\r\n");
    const field = std.mem.findScalar(u8, head, ' ') orelse return error.TestUnexpectedRequest;
    const rest = head[field + 1 ..];
    const end = std.mem.findScalar(u8, rest, ' ') orelse return error.TestUnexpectedRequest;
    while (true) {
        const header = try r.takeDelimiterInclusive('\n');
        if (header.len <= 2) break;
    }
    return asked.record(rest[0..end]);
}

/// Answers `count` requests on `server`, each with the route for its target,
/// on a connection of its own.
fn serveRoutes(server: *Io.net.Server, asked: *Asked, count: usize, routes: []const Route) !void {
    for (0..count) |_| {
        const stream = try server.accept(std.testing.io);
        var in: [2048]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        const target = readTarget(&r.interface, asked) catch |err| {
            stream.close(std.testing.io);
            return err;
        };
        const route: Route = found: {
            for (routes) |route| {
                if (std.mem.eql(u8, route.target, target)) break :found route;
            }
            break :found .{ .target = target, .status = "404 Not Found" };
        };
        var out: [1024]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        w.interface.print("HTTP/1.1 {s}\r\n{s}content-length: {d}\r\nconnection: close\r\n\r\n", .{ route.status, route.headers, route.body.len }) catch {};
        w.interface.writeAll(route.body) catch {};
        w.interface.flush() catch {};
        stream.close(std.testing.io);
    }
}

/// Answers the sign-in's requests until it reaches an action.
fn answerSignIn(client: *http.Client, a: *Auth) !?Action {
    while (a.actions.items.len == 0) switch (try client.next(answer_wait_ms)) {
        .fetched => |f| _ = try a.fetched(f.key, f.status, f.media, f.challenge, f.location, f.body),
        .timeout => return null,
        else => {},
    };
    return a.actions.items[0];
}

test "discovery follows a redirect to the authorisation server's metadata on the same origin" {
    const testing = std.testing;
    var loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try loopback.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var origin_buf: [64]u8 = undefined;
    const origin = try std.mem.print(&origin_buf, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    // A hosted plugin's MCP endpoint, which is also its issuer.
    var server_url_buf: [96]u8 = undefined;
    const server_url = try std.mem.print(&server_url_buf, "{s}/plugin/mcp", .{origin});
    var prm_buf: [256]u8 = undefined;
    const prm = try std.mem.print(&prm_buf, "{{\"resource\":\"{s}\",\"authorization_servers\":[\"{s}\"]}}", .{ server_url, server_url });
    var meta_buf: [512]u8 = undefined;
    const meta = try std.mem.print(&meta_buf, "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/authorize\",\"token_endpoint\":\"{s}/token\",\"code_challenge_methods_supported\":[\"S256\"]}}", .{ server_url, origin, origin });
    const routes = [_]Route{
        .{ .target = "/.well-known/oauth-protected-resource/plugin/mcp", .status = "200 OK", .headers = "content-type: application/json\r\n", .body = prm },
        // The metadata moved, to another path of the same origin: discovery follows it.
        .{ .target = "/.well-known/oauth-authorization-server/plugin/mcp", .status = "301 Moved Permanently", .headers = "content-type: text/html\r\nlocation: /as/oauth-authorization-server/plugin/mcp\r\n", .body = "<html>moved</html>" },
        .{ .target = "/as/oauth-authorization-server/plugin/mcp", .status = "200 OK", .headers = "content-type: application/json\r\n", .body = meta },
    };
    var asked: Asked = .{};
    var serving = try testing.io.concurrent(serveRoutes, .{ &server, &asked, routes.len + 2, &routes });
    // The test checks what the sign-in did; an error the server task returns
    // once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};

    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = server_url });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, server_url, .{ .client_id = "c1" }, null);
    defer a.deinit();
    // The challenge says where the resource metadata is, so no probe goes out.
    a.challenge_url = try testing.allocator.dupe(u8, "/.well-known/oauth-protected-resource/plugin/mcp");
    try a.signIn("http://127.0.0.1:9/callback");
    const action = (try answerSignIn(&client, &a)) orelse {
        asked.print();
        return error.TestTimeout;
    };
    const link = switch (action) {
        .authorize => |url| url,
        .sign_in_failed => |f| {
            // A sign-in that failed where this test expects a browser to open
            // says which targets it asked for.
            std.debug.print("the sign-in failed: {s}\n", .{@tagName(f.why)});
            asked.print();
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.startsWith(u8, link, origin));
    try testing.expectEqual(@as(usize, 3), asked.seen());
    try testing.expectEqualStrings("/as/oauth-authorization-server/plugin/mcp", asked.at(2));
}

test "discovery refuses a metadata redirect to another origin, naming it and why" {
    const testing = std.testing;
    // The origin the metadata would send the sign-in to, which fx never asks.
    var elsewhere: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var other = try elsewhere.listen(testing.io, .{ .reuse_address = true });
    defer other.deinit(testing.io);
    var other_buf: [64]u8 = undefined;
    const other_origin = try std.mem.print(&other_buf, "http://127.0.0.1:{d}", .{other.socket.address.getPort()});

    var loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try loopback.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var origin_buf: [64]u8 = undefined;
    const origin = try std.mem.print(&origin_buf, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    var server_url_buf: [96]u8 = undefined;
    const server_url = try std.mem.print(&server_url_buf, "{s}/plugin/mcp", .{origin});
    var prm_buf: [256]u8 = undefined;
    const prm = try std.mem.print(&prm_buf, "{{\"resource\":\"{s}\",\"authorization_servers\":[\"{s}\"]}}", .{ server_url, server_url });
    var moved_buf: [160]u8 = undefined;
    const moved = try std.mem.print(&moved_buf, "content-type: text/html\r\nlocation: {s}/as\r\n", .{other_origin});
    const routes = [_]Route{
        .{ .target = "/.well-known/oauth-protected-resource/plugin/mcp", .status = "200 OK", .headers = "content-type: application/json\r\n", .body = prm },
        .{ .target = "/.well-known/oauth-authorization-server/plugin/mcp", .status = "302 Found", .headers = moved, .body = "<html>moved</html>" },
        .{ .target = "/.well-known/openid-configuration/plugin/mcp", .status = "404 Not Found", .headers = "content-type: text/plain\r\n", .body = "not found" },
        .{ .target = "/plugin/mcp/.well-known/openid-configuration", .status = "404 Not Found", .headers = "content-type: text/plain\r\n", .body = "not found" },
    };
    var asked: Asked = .{};
    var serving = try testing.io.concurrent(serveRoutes, .{ &server, &asked, routes.len + 2, &routes });
    defer serving.cancel(testing.io) catch {};

    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = server_url });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, server_url, .{ .client_id = "c1" }, null);
    defer a.deinit();
    a.challenge_url = try testing.allocator.dupe(u8, "/.well-known/oauth-protected-resource/plugin/mcp");
    try a.signIn("http://127.0.0.1:9/callback");
    const action = (try answerSignIn(&client, &a)) orelse {
        asked.print();
        return error.TestTimeout;
    };
    switch (action) {
        .sign_in_failed => |f| {
            try testing.expectEqual(Failure.metadata_redirect, f.why);
            // The words name the address it refused and why it refused it.
            try testing.expect(std.mem.find(u8, f.message.?, other_origin) != null);
            try testing.expect(std.mem.find(u8, f.message.?, "another origin") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    // Nothing was asked of the other origin: the sign-in went on with the
    // candidates it had, and its words kept the first refusal.
    try testing.expectEqual(@as(usize, 4), asked.seen());
    try testing.expectEqualStrings("/.well-known/openid-configuration/plugin/mcp", asked.at(2));
}

const FakeAuthIo = struct {
    var base: std.Io = undefined;
    var vtable: std.Io.VTable = undefined;
    var calls: std.atomic.Value(u32) = .init(0);
    var auth_calls: std.atomic.Value(u32) = .init(0);
    var auth_ip: []const u8 = "10.0.0.5";
    var mcp_ip: ?[]const u8 = null;
    var mcp_target: ?std.Io.net.IpAddress = null;

    fn init(auth: []const u8, mcp: ?[]const u8, target: ?std.Io.net.IpAddress) std.Io {
        base = std.testing.io;
        vtable = base.vtable.*;
        vtable.netLookup = lookup;
        vtable.netConnectIp = connect;
        auth_ip = auth;
        mcp_ip = mcp;
        mcp_target = target;
        calls.store(0, .release);
        auth_calls.store(0, .release);
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn prepareTls(hc: *std.http.Client, _: std.Uri) anyerror!void {
        hc.now = .zero;
    }

    fn serveOnce401(server: *std.Io.net.Server) void {
        const stream = server.accept(std.testing.io) catch return;
        defer stream.close(std.testing.io);
        var in: [1024]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        while ((r.interface.takeDelimiterInclusive('\n') catch return).len > 2) {}
        var out: [256]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        w.interface.writeAll("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        w.interface.flush() catch return;
    }

    fn lookup(_: ?*anyopaque, host: std.Io.net.HostName, queue: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        defer queue.close(base);
        const text = if (std.mem.eql(u8, host.bytes, "auth.example"))
            auth_ip
        else if (std.mem.eql(u8, host.bytes, "mcp.example"))
            mcp_ip orelse return error.UnknownHostName
        else
            host.bytes;
        const addr = std.Io.net.IpAddress.parse(text, options.port) catch return error.UnknownHostName;
        queue.putOne(base, .{ .address = addr }) catch return;
    }

    fn connect(u: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        _ = calls.fetchAdd(1, .acq_rel);
        const parsed_auth = std.Io.net.IpAddress.parse(auth_ip, address.getPort()) catch null;
        if (parsed_auth) |pa| if (pa.eql(address)) {
            _ = auth_calls.fetchAdd(1, .acq_rel);
        };
        if (mcp_ip) |ip| if (mcp_target) |target| {
            const pm = std.Io.net.IpAddress.parse(ip, address.getPort()) catch return error.ConnectionRefused;
            if (pm.eql(address)) {
                var t = target;
                return base.vtable.netConnectIp(u, &t, options);
            }
        };
        return error.ConnectionRefused;
    }
};

test "sign-in surfaces the refused address when discovery or redemption resolves to a private address" {
    const testing = std.testing;
    const io = FakeAuthIo.init("10.0.0.5", null, null);
    var client: http.Client = undefined;
    try client.init(io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .prepare_tls = FakeAuthIo.prepareTls });
    defer client.deinit();
    // Discovery refusal carries the refused address on `.internal_endpoint`.
    {
        var a: Auth = .init(io, testing.allocator, &client, "https://93.184.216.34/mcp", .{}, null);
        defer a.deinit();
        a.flow.phase = .discovering;
        a.stage = .server_metadata;
        a.prm = .{ .resource = "https://93.184.216.34/mcp", .issuer = "https://auth.example", .scopes = null };
        a.flow_key = a.newKey();
        try client.fetch(a.flow_key, .get, "https://auth.example/.well-known/oauth-authorization-server", null, "", &.{});
        const got = (try client.next(5_000)).fetched;
        try testing.expect(try a.fetched(got.key, got.status, got.media, got.challenge, null, got.body));
        try testing.expectEqual(@as(usize, 1), a.actions.items.len);
        const failed = a.actions.items[0].sign_in_failed;
        try testing.expectEqual(Failure.internal_endpoint, failed.why);
        try testing.expectEqualStrings("refused private address 10.0.0.5:443", failed.message.?);
    }
    // Redemption refusal also reports `.internal_endpoint` with the refused address.
    {
        var a: Auth = .init(io, testing.allocator, &client, "https://93.184.216.34/mcp", .{}, null);
        defer a.deinit();
        a.flow.phase = .redeeming;
        a.stage = .token;
        a.flow_key = a.newKey();
        try client.fetch(a.flow_key, .post, "https://auth.example/token", "grant_type=authorization_code", "application/x-www-form-urlencoded", &.{});
        const got = (try client.next(5_000)).fetched;
        try testing.expect(try a.fetched(got.key, got.status, got.media, got.challenge, null, got.body));
        try testing.expectEqual(@as(usize, 1), a.actions.items.len);
        const failed = a.actions.items[0].sign_in_failed;
        try testing.expectEqual(Failure.internal_endpoint, failed.why);
        try testing.expectEqualStrings("refused private address 10.0.0.5:443", failed.message.?);
    }
    try testing.expectEqual(@as(u32, 0), FakeAuthIo.calls.load(.acquire));
}

test "saved v0.0.21 credential stays intact when refresh resolves to a private address" {
    const testing = std.testing;
    const io = FakeAuthIo.init("10.0.0.5", null, null);
    var client: http.Client = undefined;
    try client.init(io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .prepare_tls = FakeAuthIo.prepareTls });
    defer client.deinit();
    var a: Auth = .init(io, testing.allocator, &client, "https://93.184.216.34/mcp", .{}, null);
    defer a.deinit();
    const saved =
        "{\"access\":\"at-0021\",\"refresh\":\"rt-0021\",\"expires_at_ms\":0,\"skew_ms\":30000," ++
        "\"token_endpoint\":\"https://auth.example/token\",\"revocation_endpoint\":null," ++
        "\"resource\":\"https://93.184.216.34/mcp\",\"client_id\":\"c1\",\"client_secret\":\"cs1\"," ++
        "\"method\":\"client_secret_basic\",\"scope\":[\"read\"],\"step_up\":[]}";
    try testing.expect(try a.restore(saved));
    try a.beforeSend(1);
    try testing.expect(a.refresh_key != 0);
    const got = (try client.next(5_000)).fetched;
    try testing.expectEqual(@as(u16, 0), got.status);
    try testing.expectEqualStrings("refused private address 10.0.0.5:443", got.refused.?);
    try testing.expect(try a.fetched(got.key, got.status, got.media, got.challenge, null, got.body));
    try testing.expectEqual(@as(u64, 0), a.refresh_key);
    try testing.expect(!a.refresh_probing);
    try testing.expect(!a.refresh_unanswered);
    for (a.actions.items) |action| {
        try testing.expect(action != .save);
        try testing.expect(action != .needs_sign_in);
    }
    try testing.expectEqualStrings("at-0021", a.access.?);
    try testing.expectEqualStrings("rt-0021", a.refresh_token.?);
    try testing.expectEqualStrings("https://auth.example/token", a.cred.?.token_endpoint);
    try testing.expectEqual(@as(u32, 0), FakeAuthIo.calls.load(.acquire));
}

test "saved v0.0.21 credential on a private hostname MCP server probes and refreshes without signing out" {
    const testing = std.testing;
    var listen_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(FakeAuthIo.serveOnce401, .{&server});
    defer serving.cancel(testing.io);
    const io = FakeAuthIo.init("10.0.0.2", "10.0.0.1", server.socket.address);
    var client: http.Client = undefined;
    try client.init(io, testing.allocator, .{ .url = "http://mcp.example/mcp", .prepare_tls = FakeAuthIo.prepareTls });
    defer client.deinit();
    var a: Auth = .init(io, testing.allocator, &client, "http://mcp.example/mcp", .{}, null);
    defer a.deinit();
    const saved =
        "{\"access\":\"at-0021\",\"refresh\":\"rt-0021\",\"expires_at_ms\":0,\"skew_ms\":30000," ++
        "\"token_endpoint\":\"https://auth.example/token\",\"revocation_endpoint\":null," ++
        "\"resource\":\"http://mcp.example/mcp\",\"client_id\":\"c1\",\"client_secret\":\"cs1\"," ++
        "\"method\":\"client_secret_basic\",\"scope\":[\"read\"],\"step_up\":[]}";
    try testing.expect(try a.restore(saved));
    try a.beforeSend(1);
    // First refresh is refused because mcp.example is still `.unknown`.
    const first = (try client.next(5_000)).fetched;
    try testing.expectEqualStrings("refused private address 10.0.0.2:443", first.refused.?);
    try testing.expectEqual(@as(u32, 0), FakeAuthIo.auth_calls.load(.acquire));
    try testing.expect(try a.fetched(first.key, first.status, first.media, first.challenge, null, first.body));
    try testing.expect(a.refresh_probing and a.refresh_key != 0);
    // Probe contacts mcp.example; getpeername classifies it as `.private` and retries refresh.
    const probe = (try client.next(5_000)).fetched;
    try testing.expectEqual(@as(u16, 401), probe.status);
    try testing.expectEqual(http.PeerKind.private, client.serverPeer());
    try testing.expect(try a.fetched(probe.key, probe.status, probe.media, probe.challenge, null, probe.body));
    try testing.expect(!a.refresh_probing and a.refresh_key != 0);
    const retry = (try client.next(5_000)).fetched;
    try testing.expectEqual(@as(?[]const u8, null), retry.refused);
    try testing.expectEqual(@as(u32, 1), FakeAuthIo.auth_calls.load(.acquire));
    // Delivering the token endpoint's 200 refreshes the credential without signing out.
    try testing.expect(try a.fetched(retry.key, 200, "application/json", null, null, "{\"access_token\":\"at-new\",\"token_type\":\"Bearer\",\"refresh_token\":\"rt-new\",\"expires_in\":3600}"));
    try testing.expectEqualStrings("at-new", a.access.?);
    try testing.expectEqualStrings("rt-new", a.refresh_token.?);
    for (a.actions.items) |action| try testing.expect(action != .needs_sign_in);
}

test "stale resource metadata refusal does not leak into a later server metadata failure" {
    const testing = std.testing;
    var client: http.Client = undefined;
    try client.init(testing.io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .max_in_flight = 0 });
    defer client.deinit();
    var a: Auth = .init(testing.io, testing.allocator, &client, "https://93.184.216.34/mcp", .{}, null);
    defer a.deinit();
    a.flow.phase = .discovering;
    a.stage = .resource_metadata;
    a.discovery_refusal = .{ .internal_addr = {} };
    a.refused_media = "refused private address 10.0.0.5:443";
    a.flow_key = a.newKey();
    try testing.expect(try a.fetched(a.flow_key, 200, "application/json", null, null, "{\"resource\":\"https://93.184.216.34/mcp\",\"authorization_servers\":[\"https://auth.example\"]}"));
    try testing.expectEqual(@as(@TypeOf(a.discovery_refusal), null), a.discovery_refusal);
    // Cancel the auto-started AS-metadata fetch and report 404 across remaining candidates.
    while (a.flow_key != 0) {
        const k = a.flow_key;
        client.cancel(k);
        a.candidates = &.{};
        try testing.expect(try a.fetched(k, 404, "text/plain", null, null, "not found"));
    }
    try testing.expectEqual(@as(usize, 1), a.actions.items.len);
    const failed = a.actions.items[0].sign_in_failed;
    try testing.expectEqual(Failure.discovery, failed.why);
    try testing.expectEqual(@as(?[]const u8, null), failed.message);
}
