const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const oauth = @import("../auth/oauth.zig");
const io = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const browser = @import("../auth/browser_callback.zig");
const login_flow = @import("../auth/login_flow.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const transport_mod = @import("../auth/oauth_transport.zig");
const secret = @import("../auth/secret.zig");
const host = @import("../hosts/host.zig");
const output = @import("../output/output_contracts.zig");
const json_decode = @import("../shared/json_decode.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const Allocator = std.mem.Allocator;
const callback_url = "https://fx.sh/api/slack/oauth/callback";
const bot_scope = "app_mentions:read";
const authorization_lifetime: std.Io.Clock.Duration = .{ .raw = .fromSeconds(300), .clock = .boot };

pub const Action = enum { install, status, refresh };
pub const Options = struct { action: Action, format: output.OutputFormat = .text };
pub fn parse(args: []const [:0]const u8) !Options {
    var action: ?Action = null;
    var format: output.OutputFormat = .text;
    var parser: cli_flags.Parser = .init(command_specs.packed_slack_options, args);
    while (parser.next() catch return error.InvalidSlackArguments) |item| switch (item) {
        .positional => |word| {
            if (action != null) return error.InvalidSlackArguments;
            action = std.meta.stringToEnum(Action, word) orelse return error.InvalidSlackArguments;
        },
        .option => format = .json,
    };
    return .{ .action = action orelse return error.InvalidSlackArguments, .format = format };
}

const Config = struct { client_id: []const u8, app_id: []const u8, team_id: []const u8, redirect_uri: []const u8, scope: []const u8 };
const Installation = struct {
    version: u8 = 1,
    bridge_origin: []const u8,
    client_id: []const u8,
    app_id: []const u8,
    team_id: []const u8,
    bot_user_id: []const u8,
    bot_id: []const u8,
    installed_by: []const u8,
    scope: []const u8,
    access_token: []const u8,
    refresh_token: ?[]const u8,
    expires_at_ms: ?i64,
    refresh_expires_at_ms: ?i64,
};

// The caller supplies an arena; the returned snapshot borrows its allocations.
pub fn run(alloc: Allocator, action: Action, transport: transport_mod.Provider, opener: host.UrlOpener) !output.SlackSnapshot {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SlackInstallationUnsupported;
    const origin = io.getenv("FX_TEST_SLACK_ORIGIN") orelse "https://fx.sh";
    if (!std.mem.eql(u8, origin, "https://fx.sh") and !test_origin(origin)) return error.InvalidSlackTestOrigin;
    const home = io.homeDir() orelse return error.HomeNotSet;
    var home_dir = io.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) };
    defer home_dir.close();
    var root = try io.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer root.close();
    var dir = try io.openOrCreateVerifiedPrivateDir(&root, "slack");
    defer dir.close();
    var lock = try io.acquireTimedAdvisoryLock(&dir, "installation.lock", 2_000);
    defer lock.release();
    const previous = try load(alloc, &dir);
    if (action == .status) return snapshot(action, previous);
    if (previous) |value| {
        if (!std.mem.eql(u8, value.bridge_origin, origin)) return error.SlackInstallationOriginMismatch;
    }
    if (action == .refresh and previous == null) return error.SlackInstallationMissing;
    // Checked before the config request, so a hung-up terminal ends the install with no request.
    if (action == .install) try failIfTerminalsHungUp();
    const config_url = try fmt_rt.allocPrint(alloc, "{s}/api/slack/install/config", .{origin});
    // fx.sh answers with JSON strings, which `validate_config` then checks,
    // so a field as an array of numbers is refused.
    const config = (try json_decode.text_only.parseFromSlice(Config, alloc, try request(alloc, transport, .get, config_url, null, null, .stops_at_cancel), .{ .allocate = .alloc_always })).value;
    try validate_config(config);
    const token_url = if (test_origin(origin)) try fmt_rt.allocPrint(alloc, "{s}/api/oauth.v2.access", .{origin}) else "https://slack.com/api/oauth.v2.access";
    const identity_url = if (test_origin(origin)) try fmt_rt.allocPrint(alloc, "{s}/api/auth.test", .{origin}) else "https://slack.com/api/auth.test";
    var form: std.Io.Writer.Allocating = .init(alloc);
    try append(&form.writer, "client_id", config.client_id, true);
    var accepted: ?browser.Accepted(oauth.FormCallback) = null;
    var saved = false;
    defer if (accepted) |*value| {
        // The install's own result reaches the terminal; this page only tells the browser.
        respond_completion(value.stream, origin, saved) catch {};
        value.deinit();
    };
    if (action == .install) {
        const deadline = std.Io.Clock.Timestamp.fromNow(io.getIo(), authorization_lifetime);
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io.getIo(), .{ .reuse_address = false });
        defer listener.deinit(io.getIo());
        var entropy: [32]u8 = undefined;
        try io.getIo().randomSecure(&entropy);
        var verifier_buf: [43]u8 = undefined;
        const verifier = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&verifier_buf, &entropy);
        defer std.crypto.secureZero(u8, @volatileCast(verifier_buf[0..]));
        defer std.crypto.secureZero(u8, @volatileCast(entropy[0..]));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
        var challenge_buf: [43]u8 = undefined;
        const challenge = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&challenge_buf, &digest);
        try io.getIo().randomSecure(&entropy);
        var state_buf: [43]u8 = undefined;
        const state = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&state_buf, &entropy);
        const start_url = try fmt_rt.allocPrint(alloc, "{s}/api/slack/install?state={s}&challenge={s}&port={d}", .{ origin, state, challenge, listener.socket.address.getPort() });
        // Checked before the message, so a hung-up terminal ends quietly with no output and no browser.
        try failIfTerminalsHungUp();
        try writeProgress("Authorize the workspace installation in your browser. Keep fx running.\n");
        if (io.getenv("FX_NO_OPEN_BROWSER") != null or !try opener.open(alloc, start_url)) {
            try writeProgress(try fmt_rt.allocPrint(alloc, "Open on this computer: {s}\n", .{start_url}));
        }
        var context = oauth.FormCallbackContext{
            .expected_state = state,
            .invalid_error = error.InvalidSlackCallback,
            .require_visible_ascii = true,
            .max_value_bytes = 8192,
        };
        var cancelled: std.atomic.Value(bool) = .init(false);
        while (accepted == null) {
            if (deadline.durationFromNow(io.getIo()).raw.nanoseconds <= 0) return error.SlackAuthorizationExpired;
            try failIfTerminalsHungUp();
            accepted = try browser.await_form(oauth.FormCallback, oauth.parseFormCallback, alloc, &listener, &context, &cancelled, null, origin);
        }
        if (deadline.durationFromNow(io.getIo()).raw.nanoseconds <= 0) return error.SlackAuthorizationExpired;
        if (accepted.?.callback.denied) return error.SlackAuthorizationDenied;
        try append(&form.writer, "redirect_uri", callback_url, false);
        try append(&form.writer, "code", accepted.?.callback.code.?, false);
        try append(&form.writer, "code_verifier", verifier, false);
    } else {
        const current = previous.?;
        if (!std.mem.eql(u8, current.client_id, config.client_id) or !std.mem.eql(u8, current.app_id, config.app_id) or !std.mem.eql(u8, current.team_id, config.team_id)) return error.SlackInstallationIdentityMismatch;
        const refresh = current.refresh_token orelse return snapshot(action, previous);
        if (current.refresh_expires_at_ms.? <= io.milliTimestamp()) return error.SlackRefreshExpired;
        try append(&form.writer, "grant_type", "refresh_token", false);
        try append(&form.writer, "refresh_token", refresh, false);
    }
    const issued_at = io.milliTimestamp();
    const exchange = try request(alloc, transport, .post_form, token_url, form.written(), null, .runs_once_sent);
    var record = try installation(alloc, exchange, config, origin, if (action == .refresh) previous else null, issued_at);
    const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{record.access_token});
    defer secret.zeroAndFree(alloc, authorization);
    const identity = try request(alloc, transport, .post_form, identity_url, "", authorization, .runs_once_sent);
    try validate_identity(alloc, identity, &record, if (action == .refresh) previous else null);
    var serialized: std.Io.Writer.Allocating = .init(alloc);
    try text_utils.writeJsonCompact(record, &serialized.writer);
    try io.durableReplaceVerified(alloc, &dir, "installation.json", serialized.written());
    saved = true;
    return snapshot(action, record);
}

/// Writes a prompt to stderr, which carries it because `--json` owns stdout. A
/// terminal that hung up ends the run, and so does a closed reader, as the
/// `login` writes do (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn writeProgress(text: []const u8) !void {
    std.Io.File.stderr().writeStreamingAll(io.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDERR_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

/// Ends the browser wait when stdin, stdout, or stderr is a terminal that hung
/// up. stdin and stdout are checked as `login` checks them; stderr is checked
/// too, because the prompt goes there.
fn failIfTerminalsHungUp() error{TerminalHungUp}!void {
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    if (terminal_hangup.terminalHungUp(std.posix.STDERR_FILENO)) return error.TerminalHungUp;
}

fn respond_completion(stream: std.Io.net.Stream, origin: []const u8, saved: bool) !void {
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io.getIo(), &buffer);
    try fmt_rt.print(
        &writer.interface,
        "HTTP/1.1 303 See Other\r\n" ++
            "Location: {s}/api/slack/install/complete?result={s}\r\n" ++
            "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" ++
            "Content-Length: 0\r\nConnection: close\r\n\r\n",
        .{ origin, if (saved) "success" else "failed" },
    );
    try writer.interface.flush();
}

fn test_origin(value: []const u8) bool {
    if (!std.mem.startsWith(u8, value, "http://127.0.0.1:")) return false;
    const digits = value[17..];
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
    const port = std.fmt.parseInt(u16, digits, 10) catch return false;
    return port >= 1024;
}

/// How a cancel from the caller's transport ends a request.
const OnCancel = enum {
    stops_at_cancel,
    /// The code or refresh exchange and the identity check after it. Once
    /// the exchange is sent, Slack has spent the code or rotated the refresh
    /// token, so both run to their end and the new tokens are saved
    /// (`transport_mod.Request.outlives_cancel`).
    runs_once_sent,
};

fn request(alloc: Allocator, transport: transport_mod.Provider, method: transport_mod.Method, url: []const u8, payload: ?[]const u8, authorization: ?[]const u8, on_cancel: OnCancel) ![]u8 {
    var response = try transport.execute(alloc, .{
        .method = method,
        .url = url,
        .payload = payload,
        .authorization = authorization,
        .deadline = .{ .raw = std.Io.Clock.awake.now(io.getIo()).addDuration(.fromSeconds(15)), .clock = .awake },
        .outlives_cancel = on_cancel == .runs_once_sent,
    });
    if (response.disposition != .accepted or response.body.len > 65536) {
        response.deinit(alloc);
        return error.SlackRequestFailed;
    }
    return response.takeBody();
}

fn valid_id(value: []const u8, prefixes: []const u8) bool {
    if (value.len < 2 or value.len > 64 or std.mem.findScalar(u8, prefixes, value[0]) == null) return false;
    for (value[1..]) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

fn validate_config(value: Config) !void {
    var digits = std.mem.splitScalar(u8, value.client_id, '.');
    var count: usize = 0;
    while (digits.next()) |part| {
        if (part.len == 0 or part.len > 32) return error.InvalidSlackConfiguration;
        for (part) |c| if (!std.ascii.isDigit(c)) return error.InvalidSlackConfiguration;
        count += 1;
    }
    if (count != 2 or !valid_id(value.app_id, "A") or !valid_id(value.team_id, "T") or !std.mem.eql(u8, value.scope, bot_scope) or !std.mem.eql(u8, value.redirect_uri, callback_url)) return error.InvalidSlackConfiguration;
}

fn object(alloc: Allocator, bytes: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
    if (parsed.value != .object) return error.InvalidSlackResponse;
    const value = parsed.value.object;
    const ok = value.get("ok") orelse return error.InvalidSlackResponse;
    if (ok != .bool or !ok.bool) return error.SlackRequestFailed;
    return value;
}

fn string(value: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const entry = value.get(key) orelse return error.InvalidSlackResponse;
    if (entry != .string or entry.string.len == 0 or entry.string.len > 4096) return error.InvalidSlackResponse;
    for (entry.string) |c| if (c < 0x21 or c > 0x7e) return error.InvalidSlackResponse;
    return entry.string;
}

fn identity_field(value: std.json.ObjectMap, key: []const u8, previous: ?[]const u8) ![]const u8 {
    if (!value.contains(key)) return previous orelse error.InvalidSlackResponse;
    return string(value, key);
}

fn installation(alloc: Allocator, bytes: []const u8, config: Config, origin: []const u8, previous: ?Installation, now: i64) !Installation {
    const value = try object(alloc, bytes);
    const token_type = try identity_field(value, "token_type", if (previous != null) "bot" else null);
    const scope = try identity_field(value, "scope", if (previous) |old| old.scope else null);
    const app_id = try identity_field(value, "app_id", if (previous) |old| old.app_id else null);
    const bot_user_id = try identity_field(value, "bot_user_id", if (previous) |old| old.bot_user_id else null);
    var team_id = if (previous) |old| old.team_id else @as([]const u8, "");
    if (value.get("team")) |team| {
        if (team != .object) return error.InvalidSlackResponse;
        team_id = try string(team.object, "id");
    }
    if (!std.mem.eql(u8, token_type, "bot") or !std.mem.eql(u8, scope, bot_scope) or
        !std.mem.eql(u8, app_id, config.app_id) or !std.mem.eql(u8, team_id, config.team_id) or !valid_id(bot_user_id, "UW")) return error.SlackInstallationIdentityMismatch;
    if (value.get("is_enterprise_install")) |enterprise| {
        if (enterprise != .bool or enterprise.bool) return error.SlackInstallationIdentityMismatch;
    }
    if (previous) |old| if (!std.mem.eql(u8, bot_user_id, old.bot_user_id)) return error.SlackInstallationIdentityMismatch;
    const installed_by = if (previous) |old| old.installed_by else blk: {
        const authorizer = value.get("authed_user") orelse return error.InvalidSlackResponse;
        if (authorizer != .object) return error.InvalidSlackResponse;
        break :blk try string(authorizer.object, "id");
    };
    if (!valid_id(installed_by, "UW")) return error.InvalidSlackResponse;
    const rotating = value.contains("refresh_token") or value.contains("expires_in");
    var expires: ?i64 = null;
    var refresh: ?[]const u8 = null;
    if (rotating) {
        refresh = try string(value, "refresh_token");
        const expiry = value.get("expires_in") orelse return error.InvalidSlackResponse;
        if (expiry != .integer or expiry.integer <= 0 or expiry.integer > 86400) return error.InvalidSlackResponse;
        expires = now + expiry.integer * 1000;
    } else if (previous) |old| {
        if (old.refresh_token != null) return error.InvalidSlackResponse;
    }
    return .{ .bridge_origin = origin, .client_id = config.client_id, .app_id = app_id, .team_id = team_id, .bot_user_id = bot_user_id, .bot_id = "", .installed_by = installed_by, .scope = scope, .access_token = try string(value, "access_token"), .refresh_token = refresh, .expires_at_ms = expires, .refresh_expires_at_ms = if (rotating) now + 30 * 86400_000 else null };
}

fn validate_identity(alloc: Allocator, bytes: []const u8, record: *Installation, previous: ?Installation) !void {
    const value = try object(alloc, bytes);
    const bot_id = try string(value, "bot_id");
    if (!valid_id(bot_id, "B") or !std.mem.eql(u8, try string(value, "team_id"), record.team_id) or !std.mem.eql(u8, try string(value, "user_id"), record.bot_user_id)) return error.SlackInstallationIdentityMismatch;
    if (value.get("is_enterprise_install")) |enterprise| if (enterprise != .bool or enterprise.bool) return error.SlackInstallationIdentityMismatch;
    if (previous) |old| if (!std.mem.eql(u8, bot_id, old.bot_id)) return error.SlackInstallationIdentityMismatch;
    record.bot_id = bot_id;
}

fn load(alloc: Allocator, dir: *io.VerifiedDir) !?Installation {
    var file = io.openExistingReadOnlyRegularFile(dir.dir, "installation.json", .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io.getIo());
    const stat = try file.stat(io.getIo());
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o777 != 0o600) return error.UnsafeSlackCredentialFile;
    const bytes = try io.readFileToEnd(alloc, &file, 65536);
    return try decode(alloc, bytes);
}

/// The installation a saved `installation.json` holds, when fx could have
/// written it. Every text fx saves here is visible ASCII (`string`,
/// `validate_config`), written as a JSON string, so one saved as an array of
/// numbers is not fx's. The result belongs to `alloc`, an arena.
fn decode(alloc: Allocator, bytes: []const u8) !Installation {
    const record = (try json_decode.text_only.parseFromSlice(Installation, alloc, bytes, .{ .allocate = .alloc_always })).value;
    if (record.version != 1 or !valid_id(record.app_id, "A") or !valid_id(record.team_id, "T") or !valid_id(record.bot_user_id, "UW") or !valid_id(record.bot_id, "B") or !valid_id(record.installed_by, "UW") or !std.mem.eql(u8, record.scope, bot_scope) or record.access_token.len == 0 or
        (record.refresh_token != null) != (record.expires_at_ms != null) or (record.refresh_token != null) != (record.refresh_expires_at_ms != null)) return error.InvalidSlackCredentialFile;
    return record;
}

/// The most bytes of a saved installation.json the fuzz test reads. A longer one reads as empty.
const fuzz_input_buffer_bytes = 8192;

/// A fuzzed `installation.json`: it loads or is refused, and one that loads
/// writes back as fx saves it, with every text a JSON string, to bytes that
/// load the same.
fn fuzzDecode(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_input_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const record = decode(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    var saved: std.Io.Writer.Allocating = .init(alloc);
    try text_utils.writeJsonCompact(record, &saved.writer);
    _ = try json_decode.text_only.parseFromSliceLeaky(Installation, alloc, saved.written(), .{});
    const again = try decode(alloc, saved.written());
    try std.testing.expectEqualDeep(record, again);
    var resaved: std.Io.Writer.Allocating = .init(alloc);
    try text_utils.writeJsonCompact(again, &resaved.writer);
    try std.testing.expectEqualStrings(saved.written(), resaved.written());
}

test "a saved Slack installation loads or is refused on fuzzed bytes, and what loads writes back the same" {
    const fields = "\"bridge_origin\":\"https://fx.sh\",\"client_id\":\"123.456\",\"app_id\":\"A1\",\"team_id\":\"T1\",\"bot_user_id\":\"U1\",\"bot_id\":\"B1\",\"installed_by\":\"U2\",\"scope\":\"" ++ bot_scope ++ "\"";
    try std.testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"version\":1," ++ fields ++ ",\"access_token\":\"xoxb-1\",\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
            "{\"version\":1," ++ fields ++ ",\"access_token\":\"xoxe.xoxb-1\",\"refresh_token\":\"xoxe-1\",\"expires_at_ms\":1700000000000,\"refresh_expires_at_ms\":1702592000000}",
            // A token as an array of its bytes, and one that is not UTF-8,
            // which fx never writes.
            "{\"version\":1," ++ fields ++ ",\"access_token\":[120,111,120,98],\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
            "{\"version\":1," ++ fields ++ ",\"access_token\":[255],\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
            // A refresh token with no expiry, and another version.
            "{\"version\":1," ++ fields ++ ",\"access_token\":\"xoxb-1\",\"refresh_token\":\"xoxe-1\",\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
            "{\"version\":2," ++ fields ++ ",\"access_token\":\"xoxb-1\",\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
        }) ++ @import("fuzz_corpus").slack_installation.*),
    });
}

test "every saved input of the slack_installation fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").slack_installation, fuzz_input_buffer_bytes);
}

test "a saved Slack installation loads only as fx writes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fields = "\"bridge_origin\":\"https://fx.sh\",\"client_id\":\"123.456\",\"app_id\":\"A1\",\"team_id\":\"T1\",\"bot_user_id\":\"U1\",\"bot_id\":\"B1\",\"installed_by\":\"U2\",\"scope\":\"" ++ bot_scope ++ "\"";
    const record = try decode(alloc, "{\"version\":1," ++ fields ++ ",\"access_token\":\"xoxb-1\",\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}");
    try std.testing.expectEqualStrings("xoxb-1", record.access_token);
    try std.testing.expectEqualStrings("U2", record.installed_by);
    for ([_][]const u8{
        "{\"version\":1," ++ fields ++ ",\"access_token\":[120,111,120,98],\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
        "{\"version\":1," ++ fields ++ ",\"access_token\":\"\",\"refresh_token\":null,\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
        "{\"version\":1," ++ fields ++ ",\"access_token\":\"xoxb-1\",\"refresh_token\":\"xoxe-1\",\"expires_at_ms\":null,\"refresh_expires_at_ms\":null}",
    }) |bytes| {
        if (decode(alloc, bytes)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

fn snapshot(action: Action, record: ?Installation) output.SlackSnapshot {
    return .{ .action = @tagName(action), .installed = record != null, .app_id = if (record) |r| r.app_id else null, .team_id = if (record) |r| r.team_id else null, .bot_user_id = if (record) |r| r.bot_user_id else null, .expires_at_ms = if (record) |r| r.expires_at_ms else null, .refresh_expires_at_ms = if (record) |r| r.refresh_expires_at_ms else null };
}

fn append(writer: *std.Io.Writer, key: []const u8, value: []const u8, first: bool) !void {
    if (!first) try writer.writeByte('&');
    try writer.print("{s}=", .{key});
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-_.~", byte) != null) try writer.writeByte(byte) else try writer.print("%{X:0>2}", .{byte});
    }
}

test "Slack callback consumes matching state once and rejects ambiguous fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var context = oauth.FormCallbackContext{
        .expected_state = "expected",
        .invalid_error = error.InvalidSlackCallback,
        .require_visible_ascii = true,
        .max_value_bytes = 8192,
    };
    try std.testing.expect(oauth.parseFormCallback(&context, alloc, "state=wrong&code=code") == .unrelated);
    try std.testing.expect(!context.consumed);
    const accepted = oauth.parseFormCallback(&context, alloc, "state=expected&code=code%2Bvalue");
    try std.testing.expectEqualStrings("code+value", accepted.accepted.code.?);
    try std.testing.expect(oauth.parseFormCallback(&context, alloc, "state=expected&code=code") == .unrelated);
    for ([_][]const u8{
        "state=expected&state=expected&code=code",
        "state=expected&code=code&error=denied",
        "state=expected&code=%0A",
    }) |body| {
        var invalid_context = oauth.FormCallbackContext{
            .expected_state = "expected",
            .invalid_error = error.InvalidSlackCallback,
            .require_visible_ascii = true,
            .max_value_bytes = 8192,
        };
        const invalid = oauth.parseFormCallback(&invalid_context, alloc, body);
        try std.testing.expect(invalid == .failed);
        try std.testing.expectEqual(error.InvalidSlackCallback, invalid.failed);
    }
    var missing_state_context = oauth.FormCallbackContext{
        .expected_state = "expected",
        .invalid_error = error.InvalidSlackCallback,
        .require_visible_ascii = true,
        .max_value_bytes = 8192,
    };
    try std.testing.expect(oauth.parseFormCallback(&missing_state_context, alloc, "code=code") == .unrelated);
    for ([_]struct { body: []const u8, expected: anyerror }{
        .{ .body = "state=expected&code=%zz", .expected = error.InvalidCharacter },
        .{ .body = "state=expected&code=%", .expected = error.InvalidSlackCallback },
    }) |scenario| {
        var malformed_context = oauth.FormCallbackContext{
            .expected_state = "expected",
            .invalid_error = error.InvalidSlackCallback,
            .require_visible_ascii = true,
            .max_value_bytes = 8192,
        };
        const malformed = oauth.parseFormCallback(&malformed_context, alloc, scenario.body);
        try std.testing.expectEqual(scenario.expected, malformed.failed);
    }
    var denied_context = oauth.FormCallbackContext{
        .expected_state = "expected",
        .invalid_error = error.InvalidSlackCallback,
        .require_visible_ascii = true,
        .max_value_bytes = 8192,
    };
    const denied = oauth.parseFormCallback(&denied_context, alloc, "state=expected&error=access_denied");
    try std.testing.expect(denied.accepted.denied);
    try std.testing.expect(valid_id("UBOT", "UW"));
    try std.testing.expect(valid_id("WBOT", "UW"));
    try std.testing.expect(!valid_id("BBOT", "UW"));
}

test "Slack authorization deadline includes suspended time" {
    const Clock = struct {
        awake_ns: i96 = 0,
        boot_ns: i96 = 0,

        fn now(raw: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return .{ .nanoseconds = if (clock == .boot) self.boot_ns else self.awake_ns };
        }
    };
    var clock = Clock{};
    var vtable = std.Io.failing.vtable.*;
    vtable.now = Clock.now;
    const test_io = std.Io{ .userdata = &clock, .vtable = &vtable };
    const deadline = std.Io.Clock.Timestamp.fromNow(test_io, authorization_lifetime);
    clock.awake_ns = 60 * std.time.ns_per_s;
    clock.boot_ns = clock.awake_ns;
    try std.testing.expectEqual(240 * std.time.ns_per_s, deadline.durationFromNow(test_io).raw.nanoseconds);
    clock.boot_ns += 240 * std.time.ns_per_s;
    try std.testing.expectEqual(0, deadline.durationFromNow(test_io).raw.nanoseconds);
    clock.boot_ns += std.time.ns_per_s;
    try std.testing.expect(deadline.durationFromNow(test_io).raw.nanoseconds < 0);
}

test "a Slack refresh gives back wiped every block that held its Bearer header" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    const origin = "http://127.0.0.1:4567";
    const Answers = struct {
        authorization_seen: bool = false,

        fn execute(raw: ?*anyopaque, a: Allocator, req: transport_mod.Request) anyerror!transport_mod.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const body: []const u8 = if (std.mem.endsWith(u8, req.url, "/api/slack/install/config"))
                "{\"client_id\":\"1.2\",\"app_id\":\"AFX\",\"team_id\":\"TVERCEL\",\"redirect_uri\":\"" ++ callback_url ++ "\",\"scope\":\"" ++ bot_scope ++ "\"}"
            else if (std.mem.endsWith(u8, req.url, "/api/oauth.v2.access"))
                "{\"ok\":true,\"access_token\":\"SECRET_MARK\",\"refresh_token\":\"new-refresh\",\"expires_in\":43200}"
            else blk: {
                self.authorization_seen = std.mem.eql(u8, req.authorization orelse "", "Bearer SECRET_MARK");
                break :blk "{\"ok\":true,\"bot_id\":\"BBOT\",\"team_id\":\"TVERCEL\",\"user_id\":\"WBOT\"}";
            };
            return .{ .disposition = .accepted, .body = try a.dupe(u8, body), .status = 200 };
        }

        fn neverOpens(_: ?*anyopaque, _: Allocator, _: []const u8) host.UrlOpenError!bool {
            return false;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    try environment.put("FX_TEST_SLACK_ORIGIN", origin);
    io.setEnvironMap(&environment);
    defer io.resetEnvironForTest();
    {
        var home_dir = io.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) };
        defer home_dir.close();
        var root = try io.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
        defer root.close();
        var dir = try io.openOrCreateVerifiedPrivateDir(&root, "slack");
        defer dir.close();
        try io.durableReplaceVerified(alloc, &dir, "installation.json", "{\"version\":1,\"bridge_origin\":\"" ++ origin ++ "\",\"client_id\":\"1.2\",\"app_id\":\"AFX\",\"team_id\":\"TVERCEL\",\"bot_user_id\":\"WBOT\",\"bot_id\":\"BBOT\",\"installed_by\":\"UINSTALLER\",\"scope\":\"" ++ bot_scope ++ "\",\"access_token\":\"old-access\",\"refresh_token\":\"old-refresh\",\"expires_at_ms\":1,\"refresh_expires_at_ms\":99999999999999}");
    }
    var answers: Answers = .{};
    // The arena keeps the token itself (the exchange answer and the saved
    // record), so the scan looks for the header alone.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "Bearer SECRET_MARK" };
    var arena: std.heap.ArenaAllocator = .init(scan.allocator());
    const refreshed = run(arena.allocator(), .refresh, .{ .context = &answers, .execute_fn = Answers.execute }, .{ .open_fn = Answers.neverOpens });
    arena.deinit();
    _ = try refreshed;
    try std.testing.expect(answers.authorization_seen);
    try scan.expectWiped();
}
