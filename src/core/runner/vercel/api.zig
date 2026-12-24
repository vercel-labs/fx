//! The Vercel calls that setup makes (U5, U6, U8, R5): the account, the teams,
//! the projects and the sandbox project. Each call returns an `Outcome`, and
//! the caller maps it to E6, E8 or E9. Every path segment and query value that
//! comes from user or API text is escaped here, every path segment in this folder
//! passes `pathSegment`, and every value the API returns is bounded before a caller
//! sees it. The arena a call is given owns everything it returns.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const secret = @import("../../auth/secret.zig");
const transport = @import("transport.zig");
const credentials = @import("credentials.zig");
const reply = @import("reply.zig");
const setup_retry = @import("setup_retry.zig");
const io_mod = @import("../../shared/io.zig");
const json_decode = @import("../../shared/json_decode.zig");

const Allocator = std.mem.Allocator;

/// The most teams one listing returns (U5).
pub const max_teams: usize = 300;
/// The most team pages one listing reads. A page holds up to `team_page_limit` teams.
pub const max_team_pages: usize = 16;
pub const max_team_hints: usize = 10;
const team_page_limit: usize = 100;
const project_page_limit: usize = 20;
/// The most bytes one setup reply may hold. Real list entries are large, and a page of
/// projects can be several MiB (U5). Every other REST reply keeps the transport's limit.
const setup_reply_bytes: usize = 8 * 1024 * 1024;
/// The sandbox project that setup creates, or reuses on a 409 (U6, U8).
pub const sandbox_project_name = "fx-sandbox";
pub const max_id_bytes: usize = 128;
pub const max_name_bytes: usize = 256;
pub const max_cursor_bytes: usize = 64;
/// The most items one reply may hold.
const max_reply_items: usize = 300;

/// What one call needs: where it goes, the login, the call's cancel flag, and
/// where its trace lines go.
pub const Link = struct {
    base: transport.BaseUrl,
    token: credentials.Token,
    cancel_flag: *std.atomic.Value(bool),
    trace: credentials.Trace,
    /// The deadline of one send. Tests shorten it.
    request_deadline_ms: i64 = transport.request_deadline_ms,
};

pub const User = struct {
    id: []const u8,
    default_team_id: ?[]const u8 = null,
};

pub const Team = struct {
    id: []const u8,
    slug: []const u8,
    name: []const u8,
};

pub const Project = struct {
    id: []const u8,
    name: []const u8,
};

/// A failed step: the step's name and a short reason. `describe` makes the text for E9.
pub const Failure = struct {
    step: []const u8,
    reason: Reason,

    pub const Reason = union(enum) {
        status: u16,
        timeout,
        transport,
        too_large,
        bad_reply,
    };
};

/// The result of one call. The caller maps `rejected` to E6, `failed` to E9, and
/// `canceled` to a call that ends with no mark (U7). `not_found` is the caller's to map.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        /// 401 or 403: the login is rejected.
        rejected,
        /// 404: the object is not there.
        not_found,
        /// The call's cancel flag was set.
        canceled,
        failed: Failure,
    };
}

/// The account of the login. The result holds the user's id (R5).
pub fn getUser(arena: Allocator, link: Link) Allocator.Error!Outcome(User) {
    const fetched = try fetch(arena, link, "user", .GET, "/v2/user", null);
    return settle(User, arena, "user", fetched, parseUser);
}

/// The teams of the account, in the order the API returns them, up to `max_teams`.
/// A listing that reaches `max_team_pages` pages returns the teams it has read.
pub fn listTeams(arena: Allocator, link: Link) Allocator.Error!Outcome([]const Team) {
    var teams: std.ArrayList(Team) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: usize = 0;
    while (pages < max_team_pages) : (pages += 1) {
        const path = if (cursor) |value|
            try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}&until={s}", .{ team_page_limit, try escapeComponent(arena, value) })
        else
            try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}", .{team_page_limit});
        const fetched = try fetch(arena, link, "teams", .GET, path, null);
        const page = switch (try settle(TeamsPage, arena, "teams", fetched, parseTeamsPage)) {
            .ok => |value| value,
            .rejected => return .rejected,
            .not_found => return .not_found,
            .canceled => return .canceled,
            .failed => |failure| return .{ .failed = failure },
        };
        if (page.teams.len == 0 and page.next != null) return failedAs([]const Team, "teams", .bad_reply);
        for (page.teams) |team| {
            if (teams.items.len == max_teams) break;
            try teams.append(arena, team);
        }
        if (teams.items.len == max_teams) break;
        const next = page.next orelse break;
        if (cursor) |previous| {
            if (std.mem.eql(u8, previous, next)) return failedAs([]const Team, "teams", .bad_reply);
        }
        cursor = next;
    }
    return .{ .ok = teams.items };
}

/// First page of teams for a login, capped at `max_team_hints`.
pub fn listTeamsFirstPage(arena: Allocator, link: Link) Allocator.Error!Outcome([]const Team) {
    const path = try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}", .{max_team_hints});
    const fetched = try fetch(arena, link, "teams", .GET, path, null);
    const page = switch (try settle(TeamsPage, arena, "teams", fetched, parseTeamsPage)) {
        .ok => |value| value,
        .rejected => return .rejected,
        .not_found => return .not_found,
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    };
    return .{ .ok = page.teams[0..@min(page.teams.len, max_team_hints)] };
}

/// One team by its slug or id. A segment is path text, so it is escaped.
pub fn getTeam(arena: Allocator, link: Link, slug_or_id: []const u8) Allocator.Error!Outcome(Team) {
    return getTeamBySlug(arena, link, slug_or_id);
}

/// The one rule for text that fx puts in a URL path as one segment. Escaping keeps a `/` from
/// adding a segment, but an empty, `.` or `..` segment still changes the path: the server or a
/// proxy drops it or goes up one level, so the request reaches another resource.
fn isSafePathSegment(segment: []const u8) bool {
    return segment.len > 0 and !std.mem.eql(u8, segment, ".") and !std.mem.eql(u8, segment, "..");
}

pub const PathError = Allocator.Error || error{UnsafePathSegment};

/// What a run says when a path could not be built because a segment broke `isSafePathSegment`.
pub const unsafe_segment_detail = "a name or id in the request path is empty, . or ..";

/// The detail a run prints for a path it could not build.
pub fn pathErrorText(err: PathError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.UnsafePathSegment => unsafe_segment_detail,
    };
}

/// `text` as one escaped path segment. Every path builder in this folder puts its segments in
/// through here, so no request goes out with a segment that `isSafePathSegment` refuses. A query
/// value uses `escapeComponent`.
pub fn pathSegment(arena: Allocator, text: []const u8) PathError![]u8 {
    if (!isSafePathSegment(text)) return error.UnsafePathSegment;
    return escapeComponent(arena, text);
}

/// A required id field of a reply that fx later puts in a path: `reply.textField`, and then
/// `isSafePathSegment`, so the reply is refused by the field's name before the id is used.
pub fn idField(arena: Allocator, value: ?std.json.Value, field: []const u8, max: usize, problem: *reply.Problem) reply.ParseError![]const u8 {
    const text = try reply.textField(arena, value, field, max, problem);
    if (!isSafePathSegment(text)) return problem.fail(field, .dot_segment);
    return text;
}

/// One team by its slug. A slug is path text, so it is escaped.
pub fn getTeamBySlug(arena: Allocator, link: Link, slug: []const u8) Allocator.Error!Outcome(Team) {
    const segment = pathSegment(arena, slug) catch |err| return segmentRefused(Team, "team", err);
    const path = try fmt_rt.allocPrint(arena, "/v2/teams/{s}", .{segment});
    const fetched = try fetch(arena, link, "team", .GET, path, null);
    return settle(Team, arena, "team", fetched, parseTeamReply);
}

/// The first `project_page_limit` projects of a team, newest first.
pub fn listProjects(arena: Allocator, link: Link, team_id: []const u8) Allocator.Error!Outcome([]const Project) {
    if (team_id.len == 0) return failedAs([]const Project, "projects", .bad_reply);
    const path = try fmt_rt.allocPrint(arena, "/v10/projects?teamId={s}&limit={d}", .{ try escapeComponent(arena, team_id), project_page_limit });
    const fetched = try fetch(arena, link, "projects", .GET, path, null);
    return settle([]const Project, arena, "projects", fetched, parseProjectsPage);
}

/// One project of a team by its name. A name is path text, so it is escaped.
pub fn getProjectByName(arena: Allocator, link: Link, team_id: []const u8, name: []const u8) Allocator.Error!Outcome(Project) {
    if (!isSafePathSegment(team_id)) return failedAs(Project, "project", .bad_reply);
    const segment = pathSegment(arena, name) catch |err| return segmentRefused(Project, "project", err);
    const path = try fmt_rt.allocPrint(arena, "/v9/projects/{s}?teamId={s}", .{ segment, try escapeComponent(arena, team_id) });
    const fetched = try fetch(arena, link, "project", .GET, path, null);
    return settle(Project, arena, "project", fetched, parseProjectReply);
}

/// Creates the sandbox project (U8). A 409 means it exists, so the existing
/// `sandbox_project_name` project is read and returned.
pub fn createProject(arena: Allocator, link: Link, team_id: []const u8) Allocator.Error!Outcome(Project) {
    if (team_id.len == 0) return failedAs(Project, "create project", .bad_reply);
    const path = try fmt_rt.allocPrint(arena, "/v11/projects?teamId={s}", .{try escapeComponent(arena, team_id)});
    const fetched = try fetch(arena, link, "create project", .POST, path, "{\"name\":\"" ++ sandbox_project_name ++ "\"}");
    switch (fetched) {
        .conflict => return getProjectByName(arena, link, team_id, sandbox_project_name),
        else => return settle(Project, arena, "create project", fetched, parseProjectReply),
    }
}

/// The E9 reason text: `{step}: {reason}`. The caller adds the rest of the line.
pub fn describe(buffer: []u8, failure: Failure) []const u8 {
    const text = switch (failure.reason) {
        .status => |code| fmt_rt.bufPrint(buffer, "{s}: HTTP {d}", .{ failure.step, code }),
        .timeout => fmt_rt.bufPrint(buffer, "{s}: timed out", .{failure.step}),
        .transport => fmt_rt.bufPrint(buffer, "{s}: the request failed", .{failure.step}),
        .too_large => fmt_rt.bufPrint(buffer, "{s}: the reply was too large", .{failure.step}),
        .bad_reply => fmt_rt.bufPrint(buffer, "{s}: unexpected reply", .{failure.step}),
    };
    return text catch failure.step;
}

/// `text` as one path segment or one query value. Every byte outside the RFC
/// 3986 unreserved set becomes %XX, so a `/`, `?`, `#`, `&`, `=`, `%` or space
/// cannot change the path or the query.
pub fn escapeComponent(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (isUnreserved(byte)) {
            try out.append(arena, byte);
        } else {
            try out.append(arena, '%');
            try out.append(arena, hex[byte >> 4]);
            try out.append(arena, hex[byte & 0x0f]);
        }
    }
    return out.toOwnedSlice(arena);
}

fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

// --- Requests and outcomes -------------------------------------------------

const Fetched = union(enum) {
    /// A 2xx body. `settle` wipes it once it is parsed.
    body: []u8,
    rejected,
    not_found,
    conflict,
    canceled,
    failed: Failure,
};

fn failed(step: []const u8, reason: Failure.Reason) Fetched {
    return .{ .failed = .{ .step = step, .reason = reason } };
}

fn failedAs(comptime T: type, step: []const u8, reason: Failure.Reason) Outcome(T) {
    return .{ .failed = .{ .step = step, .reason = reason } };
}

/// A segment `pathSegment` refused is a bad reply of that step, and no request goes out.
fn segmentRefused(comptime T: type, step: []const u8, err: PathError) Allocator.Error!Outcome(T) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsafePathSegment => failedAs(T, step, .bad_reply),
    };
}

/// Sends one setup request. `setup_retry.plan` decides whether a failed send goes out again.
fn fetch(
    arena: Allocator,
    link: Link,
    step: []const u8,
    method: std.http.Method,
    path: []const u8,
    body: ?[]const u8,
) Allocator.Error!Fetched {
    const call: transport.Call = .{ .step = step, .method = method, .path = path, .body = body, .max_bytes = setup_reply_bytes };
    const started_ms = io_mod.awakeMilliTimestamp();
    var deadline_ms = link.request_deadline_ms;
    var sends: u8 = 1;
    while (true) : (sends += 1) {
        const sent = transport.requestWithin(arena, link.cancel_flag, link.base, link.token, link.trace, call, deadline_ms);
        const next = setup_retry.plan(.{
            .method = method,
            .result = sendResult(sent),
            .sends = sends,
            .elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms,
            .request_deadline_ms = link.request_deadline_ms,
        });
        switch (next) {
            .done => return fetchedOf(arena, step, sent),
            .send_again => |again| {
                if (sent) |response| response.deinit(arena) else |_| {}
                if (!waitUnlessCanceled(link.cancel_flag, again.wait_ms)) return .canceled;
                traceSendAgain(link.trace, step, sends + 1);
                deadline_ms = again.deadline_ms;
            },
        }
    }
}

/// The slice a wait sleeps before it checks the cancel flag again.
const wait_slice_ms: i64 = 20;

/// Waits `wait_ms`. Returns false as soon as the call is canceled (R2.4).
fn waitUnlessCanceled(cancel_flag: *std.atomic.Value(bool), wait_ms: i64) bool {
    const end_ms = io_mod.awakeMilliTimestamp() + wait_ms;
    while (!cancel_flag.load(.seq_cst)) {
        const left_ms = end_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return true;
        io_mod.sleep(@intCast(@min(left_ms, wait_slice_ms) * std.time.ns_per_ms));
    }
    return false;
}

/// One trace line per extra send: the step and the send's number only (R4.8).
fn traceSendAgain(trace: credentials.Trace, step: []const u8, send_number: u8) void {
    var buffer: [256]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel request: step {s}, send {d}", .{ step, send_number }) catch return;
    trace.write(text);
}

/// The outcome of a send fx keeps. A reply can quote the token the request sent, and the arena
/// gives its blocks back as they are, so every body is wiped once fx is done with it: here for
/// any status but 2xx, and in `settle` for a 2xx body (R4.8).
fn fetchedOf(arena: Allocator, step: []const u8, sent: transport.RequestError!transport.Response) Allocator.Error!Fetched {
    const response = sent catch |err| return requestFailure(step, err);
    if (response.status >= 200 and response.status <= 299) return .{ .body = response.body };
    response.deinit(arena);
    return switch (response.status) {
        401, 403 => .rejected,
        404 => .not_found,
        409 => .conflict,
        else => failed(step, .{ .status = response.status }),
    };
}

/// What one send ended with, as `setup_retry` reads it.
fn sendResult(sent: transport.RequestError!transport.Response) setup_retry.Result {
    const response = sent catch |err| return switch (err) {
        error.Timeout, error.TransportFailed => .no_answer,
        error.OutOfMemory, error.Cancelled, error.BodyTooLarge, error.InvalidPath => .stopped,
    };
    return .{ .status = response.status };
}

fn requestFailure(step: []const u8, err: transport.RequestError) Allocator.Error!Fetched {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .canceled,
        error.Timeout => return failed(step, .timeout),
        error.BodyTooLarge => return failed(step, .too_large),
        error.TransportFailed, error.InvalidPath => return failed(step, .transport),
    }
}

fn settle(
    comptime T: type,
    arena: Allocator,
    step: []const u8,
    fetched: Fetched,
    comptime parse: Parse(T),
) Allocator.Error!Outcome(T) {
    switch (fetched) {
        .body => |bytes| {
            // Every value a parse returns is copied out of the reply, so the reply can be wiped.
            defer secret.zeroAndFree(arena, bytes);
            const value = parseWiped(T, arena, bytes, parse) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadReply => return failedAs(T, step, .bad_reply),
            };
            return .{ .ok = value };
        },
        .rejected => return .rejected,
        .not_found => return .not_found,
        .conflict => return failedAs(T, step, .{ .status = 409 }),
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    }
}

// --- Reply parsing -----------------------------------------------------------

const ParseError = reply.ParseError;
const Parse = reply.Parse;
const parseWiped = reply.parseWiped;
const objectOf = reply.objectOf;
const requiredText = reply.requiredText;

const TeamsPage = struct {
    teams: []const Team,
    next: ?[]const u8,
};

// The fields fx reads from a setup reply. A field is an optional JSON value so `requiredText`
// checks its type and length; a field fx does not read is not in these structs, so it is
// skipped while parsing, never kept (U5).
const UserEntry = struct {
    id: ?std.json.Value = null,
    defaultTeamId: ?std.json.Value = null,
};
const UserReply = struct { user: ?UserEntry = null };
const TeamEntry = struct {
    id: ?std.json.Value = null,
    slug: ?std.json.Value = null,
    name: ?std.json.Value = null,
};
const TeamsPageReply = struct {
    teams: ?[]const TeamEntry = null,
    pagination: ?std.json.Value = null,
};
const ProjectEntry = struct {
    id: ?std.json.Value = null,
    name: ?std.json.Value = null,
};
const ProjectsPageReply = struct { projects: ?[]const ProjectEntry = null };

/// Parses a setup reply into its typed fields on `scratch`, skipping every other field.
fn parseSetup(comptime T: type, scratch: Allocator, bytes: []const u8) ParseError!T {
    return json_decode.parseFromSliceLeaky(T, scratch, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

fn optionalText(scratch: Allocator, value: ?std.json.Value, max: usize) ParseError!?[]const u8 {
    const found = value orelse return null;
    return switch (found) {
        .null => null,
        .string => |text| if (text.len == 0) null else try requiredText(scratch, found, max),
        else => return error.BadReply,
    };
}

fn parseUser(scratch: Allocator, bytes: []const u8) ParseError!User {
    const user = (try parseSetup(UserReply, scratch, bytes)).user orelse return error.BadReply;
    return .{
        .id = try requiredText(scratch, user.id, max_id_bytes),
        .default_team_id = try optionalText(scratch, user.defaultTeamId, max_id_bytes),
    };
}

fn teamFrom(scratch: Allocator, entry: TeamEntry) ParseError!Team {
    return .{
        .id = try requiredText(scratch, entry.id, max_id_bytes),
        .slug = try requiredText(scratch, entry.slug, max_name_bytes),
        .name = try requiredText(scratch, entry.name, max_name_bytes),
    };
}

fn parseTeamReply(scratch: Allocator, bytes: []const u8) ParseError!Team {
    return teamFrom(scratch, try parseSetup(TeamEntry, scratch, bytes));
}

fn parseTeamsPage(scratch: Allocator, bytes: []const u8) ParseError!TeamsPage {
    const page = try parseSetup(TeamsPageReply, scratch, bytes);
    const items = page.teams orelse return error.BadReply;
    if (items.len > max_reply_items) return error.BadReply;
    const teams = try scratch.alloc(Team, items.len);
    for (items, 0..) |item, index| {
        teams[index] = try teamFrom(scratch, item);
    }
    return .{ .teams = teams, .next = try cursorOf(scratch, page.pagination) };
}

/// The `pagination.next` cursor. Absent or null means the last page. A number or
/// a string is a cursor. Anything else is a bad reply.
fn cursorOf(scratch: Allocator, pagination: ?std.json.Value) ParseError!?[]const u8 {
    const value = pagination orelse return null;
    switch (value) {
        .null => return null,
        else => {},
    }
    const next = (try objectOf(value)).get("next") orelse return null;
    switch (next) {
        .null => return null,
        .integer => |number| {
            if (number < 0) return error.BadReply;
            return try fmt_rt.allocPrint(scratch, "{d}", .{number});
        },
        .string => return try requiredText(scratch, next, max_cursor_bytes),
        else => return error.BadReply,
    }
}

fn projectFrom(scratch: Allocator, entry: ProjectEntry) ParseError!Project {
    return .{
        .id = try requiredText(scratch, entry.id, max_id_bytes),
        .name = try requiredText(scratch, entry.name, max_name_bytes),
    };
}

fn parseProjectReply(scratch: Allocator, bytes: []const u8) ParseError!Project {
    return projectFrom(scratch, try parseSetup(ProjectEntry, scratch, bytes));
}

fn parseProjectsPage(scratch: Allocator, bytes: []const u8) ParseError![]const Project {
    const items = (try parseSetup(ProjectsPageReply, scratch, bytes)).projects orelse return error.BadReply;
    if (items.len > max_reply_items) return error.BadReply;
    const projects = try scratch.alloc(Project, items.len);
    for (items, 0..) |item, index| {
        projects[index] = try projectFrom(scratch, item);
    }
    return projects;
}

// --- Tests -----------------------------------------------------------------

const test_server = @import("test_server.zig");

fn originFor(buffer: []u8, port_number: u16) ![]const u8 {
    return fmt_rt.bufPrint(buffer, "http://127.0.0.1:{d}", .{port_number});
}

fn linkTo(origin: []const u8, cancel: *std.atomic.Value(bool), trace: credentials.Trace) Link {
    return .{
        .base = transport.resolveBaseUrl(origin),
        .token = .{ .value = "vca_fake_api_token" },
        .cancel_flag = cancel,
        .trace = trace,
    };
}

fn expectOk(comptime T: type, outcome: Outcome(T)) !T {
    return switch (outcome) {
        .ok => |value| value,
        else => error.TestUnexpectedResult,
    };
}

fn expectFailed(comptime T: type, outcome: Outcome(T), step: []const u8, reason: Failure.Reason) !void {
    switch (outcome) {
        .failed => |failure| {
            try std.testing.expectEqualStrings(step, failure.step);
            try std.testing.expectEqualDeep(reason, failure.reason);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn teamsPageBody(arena: Allocator, first: usize, count: usize, next: ?usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"teams\":[");
    var index: usize = first;
    while (index < first + count) : (index += 1) {
        if (index != first) try out.append(arena, ',');
        const item = try fmt_rt.allocPrint(arena, "{{\"id\":\"team_{d}\",\"slug\":\"fake-{d}\",\"name\":\"Fake {d}\"}}", .{ index, index, index });
        try out.appendSlice(arena, item);
    }
    const cursor: []const u8 = if (next) |value| try fmt_rt.allocPrint(arena, "{d}", .{value}) else "null";
    const tail = try fmt_rt.allocPrint(arena, "],\"pagination\":{{\"count\":{d},\"next\":{s}}}}}", .{ count, cursor });
    try out.appendSlice(arena, tail);
    return out.toOwnedSlice(arena);
}

test "getUser reads the user id from the reply, and the token stays off the trace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "200 OK", .body = "{\"user\":{\"id\":\"user_fake_1\",\"username\":\"fake\"}}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const user = try expectOk(User, try getUser(arena_state.allocator(), link));
    server.close();
    try std.testing.expectEqualStrings("user_fake_1", user.id);
    try std.testing.expect(user.default_team_id == null);
    try std.testing.expectEqualStrings("GET /v2/user HTTP/1.1", server.line(0));
    try std.testing.expect(std.mem.find(u8, capture.captured(), "vca_fake_api_token") == null);
}

test "setup replies that quote the token are wiped before the arena gives them back" {
    // The arena gives its blocks back on `deinit` without the overwrite that
    // `free` does in safe build modes, so a reply left in it shows in every
    // build mode: a retried 503, a 401 refusal, and a 200 with a field fx skips.
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    const filler: [3000]u8 = @splat('x');
    const quoted = "invalid token " ++ transport.test_token ++ " " ++ filler[0..];
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "503 Service Unavailable", .body = "{\"error\":{\"message\":\"" ++ quoted ++ "\"}}" },
        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"" ++ quoted ++ "\"}}" },
        .{ .body = "{\"user\":{\"id\":\"user_fake_1\",\"note\":\"" ++ quoted ++ "\"}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    // While the override is honored, every request carries the test token.
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const refused = try getUser(arena_state.allocator(), link);
    const accepted = try getUser(arena_state.allocator(), link);
    const kept_id = switch (accepted) {
        .ok => |user| std.mem.eql(u8, "user_fake_1", user.id),
        else => false,
    };
    arena_state.deinit();

    try std.testing.expect(refused == .rejected);
    try std.testing.expect(kept_id);
    try scan.expectWiped();
}

// The token below is JSON-escaped, so the reply's bytes never hold it: only the parse that
// decodes it does. These pin that the parse is wiped too, in ReleaseFast, where a free does
// not overwrite a block (R4.8).
const escaped_token = "\\u0066" ++ transport.test_token[1..];

test "a teams page whose pagination quotes the token leaves no decoded copy in the arena" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var server: test_server.Server = .{ .replies = &.{
        .{ .body = "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"fake-1\",\"name\":\"Fake 1\"}],\"pagination\":{\"next\":null,\"note\":\"invalid token " ++ escaped_token ++ "\"}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const outcome = try listTeamsFirstPage(arena_state.allocator(), link);
    const kept_slug = switch (outcome) {
        .ok => |teams| teams.len == 1 and std.mem.eql(u8, "fake-1", teams[0].slug),
        else => false,
    };
    arena_state.deinit();

    try std.testing.expect(kept_slug);
    try scan.expectWiped();
}

test "a 2xx reply refused for a field that quotes the token leaves no decoded copy in the arena" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var server: test_server.Server = .{ .replies = &.{
        .{ .body = "{\"user\":{\"id\":\"user_fake_1\",\"defaultTeamId\":{\"error\":\"invalid token " ++ escaped_token ++ "\"}}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const outcome = try getUser(arena_state.allocator(), link);
    const refused = switch (outcome) {
        .failed => |failure| failure.reason == .bad_reply,
        else => false,
    };
    arena_state.deinit();

    try std.testing.expect(refused);
    try scan.expectWiped();
}

fn expectRefusedAndWiped(comptime T: type, comptime parse: Parse(T), bytes: []const u8) !void {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const parsed = parseWiped(T, arena_state.allocator(), bytes, parse);
    const refused = if (parsed) |_| false else |err| err == error.BadReply;
    arena_state.deinit();

    try scan.expectWiped();
    try std.testing.expect(refused);
}

test "setup replies refused for a later field leave no copy of an earlier field in the arena" {
    inline for (.{ transport.test_token, escaped_token }) |token| {
        const text = "\"invalid token " ++ token ++ "\"";
        const team = "{\"id\":" ++ text ++ ",\"slug\":" ++ text ++ ",\"name\":" ++ text ++ "}";
        try expectRefusedAndWiped(User, parseUser, "{\"user\":{\"id\":" ++ text ++ ",\"defaultTeamId\":7}}");
        try expectRefusedAndWiped(Team, parseTeamReply, "{\"id\":" ++ text ++ ",\"slug\":" ++ text ++ ",\"name\":7}");
        try expectRefusedAndWiped(TeamsPage, parseTeamsPage, "{\"teams\":[" ++ team ++ ",{\"id\":7}]}");
        try expectRefusedAndWiped(TeamsPage, parseTeamsPage, "{\"teams\":[" ++ team ++ "],\"pagination\":{\"next\":true}}");
        try expectRefusedAndWiped(Project, parseProjectReply, "{\"id\":" ++ text ++ ",\"name\":7}");
        try expectRefusedAndWiped([]const Project, parseProjectsPage, "{\"projects\":[{\"id\":" ++ text ++ ",\"name\":" ++ text ++ "},{\"id\":7}]}");
    }
}

test "every field a setup reply gives stays readable after its parse is wiped" {
    // Each value is JSON-escaped, so the parse decodes it into its own memory: a result that
    // still pointed there would read as wiped bytes.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: test_server.Server = .{ .replies = &.{
        .{ .body = "{\"user\":{\"id\":\"user_\\u0031\",\"defaultTeamId\":\"team_\\u0031\"}}" },
        .{ .body = "{\"teams\":[{\"id\":\"team_\\u0031\",\"slug\":\"fake-\\u0031\",\"name\":\"Fake \\u0031\"}],\"pagination\":{\"next\":\"cur\\u0073or\"}}" },
        .{ .body = "{\"teams\":[{\"id\":\"team_\\u0032\",\"slug\":\"fake-\\u0032\",\"name\":\"Fake \\u0032\"}],\"pagination\":{\"next\":null}}" },
        .{ .body = "{\"projects\":[{\"id\":\"prj_\\u0031\",\"name\":\"web-\\u0031\"}]}" },
        .{ .body = "{\"id\":\"prj_\\u0032\",\"name\":\"fx-\\u0073andbox\"}" },
        .{ .body = "{\"id\":\"team_\\u0033\",\"slug\":\"fake-\\u0033\",\"name\":\"Fake \\u0033\"}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());

    const user = try expectOk(User, try getUser(arena, link));
    const teams = try expectOk([]const Team, try listTeams(arena, link));
    const projects = try expectOk([]const Project, try listProjects(arena, link, "team_1"));
    const project = try expectOk(Project, try createProject(arena, link, "team_1"));
    const team = try expectOk(Team, try getTeamBySlug(arena, link, "fake-3"));
    server.close();

    try std.testing.expectEqualStrings("user_1", user.id);
    try std.testing.expectEqualStrings("team_1", user.default_team_id orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 2), teams.len);
    try std.testing.expectEqualStrings("team_1", teams[0].id);
    try std.testing.expectEqualStrings("fake-1", teams[0].slug);
    try std.testing.expectEqualStrings("Fake 1", teams[0].name);
    try std.testing.expectEqualStrings("Fake 2", teams[1].name);
    try std.testing.expectEqualStrings("GET /v2/teams?limit=100&until=cursor HTTP/1.1", server.line(2));
    try std.testing.expectEqual(@as(usize, 1), projects.len);
    try std.testing.expectEqualStrings("prj_1", projects[0].id);
    try std.testing.expectEqualStrings("web-1", projects[0].name);
    try std.testing.expectEqualStrings("prj_2", project.id);
    try std.testing.expectEqualStrings("fx-sandbox", project.name);
    try std.testing.expectEqualStrings("team_3", team.id);
    try std.testing.expectEqualStrings("fake-3", team.slug);
    try std.testing.expectEqualStrings("Fake 3", team.name);
}

test "getUser decodes optional defaultTeamId when present and ignores null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "200 OK", .body = "{\"user\":{\"id\":\"user_fake_1\",\"defaultTeamId\":\"team_default_1\"}}" },
        .{ .status = "200 OK", .body = "{\"user\":{\"id\":\"user_fake_2\",\"defaultTeamId\":null}}" },
        .{ .status = "200 OK", .body = "{\"user\":{\"id\":\"user_fake_3\",\"defaultTeamId\":42}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());

    const with_team = try expectOk(User, try getUser(arena_state.allocator(), link));
    try std.testing.expectEqualStrings("team_default_1", with_team.default_team_id orelse return error.TestUnexpectedResult);

    const with_null = try expectOk(User, try getUser(arena_state.allocator(), link));
    try std.testing.expect(with_null.default_team_id == null);

    try expectFailed(User, try getUser(arena_state.allocator(), link), "user", .bad_reply);
}

test "listTeamsFirstPage reads only the first page and caps at max_team_hints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page1 = try teamsPageBody(arena, 0, 12, 1000);
    var server: test_server.Server = .{ .replies = &.{.{ .status = "200 OK", .body = page1 }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const teams = try expectOk([]const Team, try listTeamsFirstPage(arena, link));
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
    try std.testing.expectEqual(max_team_hints, teams.len);
    try std.testing.expectEqualStrings("fake-0", teams[0].slug);
    try std.testing.expectEqualStrings("fake-9", teams[9].slug);
}

test "a 401 and a 403 both give rejected, and a rejected call is not retried" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"code\":\"unauthorized\"}}" },
        .{ .status = "403 Forbidden", .body = "{\"error\":{\"code\":\"forbidden\"}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .rejected);
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .rejected);
    server.close();
    try std.testing.expectEqual(@as(usize, 2), server.servedCount());
}

test "a reply with an empty, missing or non-string id is refused as a bad reply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "200 OK", .body = "{\"user\":{\"id\":\"\"}}" },
        .{ .status = "200 OK", .body = "{\"user\":{}}" },
        .{ .status = "200 OK", .body = "{\"user\":{\"id\":7}}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    for (0..3) |_| {
        try expectFailed(User, try getUser(arena_state.allocator(), link), "user", .bad_reply);
    }
}

test "a teams listing follows pagination.next, and stops at 300 teams" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page1 = try teamsPageBody(arena, 0, 120, 1000);
    const page2 = try teamsPageBody(arena, 120, 120, 2000);
    const page3 = try teamsPageBody(arena, 240, 120, 3000);
    const replies = [_]test_server.Reply{
        .{ .status = "200 OK", .body = page1 },
        .{ .status = "200 OK", .body = page2 },
        .{ .status = "200 OK", .body = page3 },
    };
    var server: test_server.Server = .{ .replies = &replies };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const teams = try expectOk([]const Team, try listTeams(arena, link));
    server.close();
    try std.testing.expectEqual(max_teams, teams.len);
    try std.testing.expectEqualStrings("team_299", teams[299].id);
    try std.testing.expectEqual(@as(usize, 3), server.servedCount());
    try std.testing.expectEqualStrings("GET /v2/teams?limit=100 HTTP/1.1", server.line(0));
    try std.testing.expectEqualStrings("GET /v2/teams?limit=100&until=1000 HTTP/1.1", server.line(1));
    try std.testing.expectEqualStrings("GET /v2/teams?limit=100&until=2000 HTTP/1.1", server.line(2));
}

test "a teams listing with no pagination.next makes one request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const single = try teamsPageBody(arena, 0, 2, null);
    const replies = [_]test_server.Reply{.{ .status = "200 OK", .body = single }};
    var server: test_server.Server = .{ .replies = &replies };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const teams = try expectOk([]const Team, try listTeams(arena, link));
    server.close();
    try std.testing.expectEqual(@as(usize, 2), teams.len);
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a teams cursor that does not move is refused as a bad reply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try teamsPageBody(arena, 0, 1, 1000);
    const second = try teamsPageBody(arena, 1, 1, 1000);
    const replies = [_]test_server.Reply{
        .{ .status = "200 OK", .body = first },
        .{ .status = "200 OK", .body = second },
    };
    var server: test_server.Server = .{ .replies = &replies };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    try expectFailed([]const Team, try listTeams(arena, link), "teams", .bad_reply);
    server.close();
    try std.testing.expectEqual(@as(usize, 2), server.servedCount());
}

test "a 404 on getTeamBySlug is not found, and the slug is escaped in the path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "404 Not Found", .body = "{\"error\":{\"code\":\"not_found\"}}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    try std.testing.expect((try getTeamBySlug(arena_state.allocator(), link, "a/b?c#d%e")) == .not_found);
    server.close();
    try std.testing.expectEqualStrings("GET /v2/teams/a%2Fb%3Fc%23d%25e HTTP/1.1", server.line(0));
}

test "listProjects and getProjectByName escape the team id and the name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "200 OK", .body = "{\"projects\":[],\"pagination\":{\"count\":0,\"next\":null}}" },
        .{ .status = "200 OK", .body = "{\"id\":\"prj_1\",\"name\":\"web/x?#%\"}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const projects = try expectOk([]const Project, try listProjects(arena_state.allocator(), link, "team_a&x=1"));
    try std.testing.expectEqual(@as(usize, 0), projects.len);
    const project = try expectOk(Project, try getProjectByName(arena_state.allocator(), link, "team_a&x=1", "web/x?#%"));
    server.close();
    try std.testing.expectEqualStrings("prj_1", project.id);
    try std.testing.expectEqualStrings("GET /v10/projects?teamId=team_a%26x%3D1&limit=20 HTTP/1.1", server.line(0));
    try std.testing.expectEqualStrings("GET /v9/projects/web%2Fx%3F%23%25?teamId=team_a%26x%3D1 HTTP/1.1", server.line(1));
}

test "a setup reply of 1 MiB is read whole (U5)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const padding = try arena.alloc(u8, 1024 * 1024);
    @memset(padding, 'x');
    const body = try arena.print("{{\"user\":{{\"id\":\"usr_1\",\"pad\":\"{s}\"}}}}", .{padding});
    var server: test_server.Server = .{ .replies = &.{.{ .body = body }} };
    try server.listen();
    try server.start();
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const user = try expectOk(User, try getUser(arena, link));
    try std.testing.expectEqualStrings("usr_1", user.id);
}

/// Counts the bytes its backing allocator holds at once, so a test can bound a parse's peak (U5).
const PeakCounter = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakCounter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakCounter = @ptrCast(@alignCast(ptr));
        const memory = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return memory;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakCounter = @ptrCast(@alignCast(ptr));
        self.live -= memory.len;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "a projects reply of twenty 200 KiB entries parses within three times its size (U5)" {
    var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"projects\":[");
    for (0..20) |index| {
        if (index > 0) try body.writer.writeAll(",");
        try body.writer.print("{{\"id\":\"prj_{d}\",\"name\":\"p{d}\",\"description\":\"", .{ index, index });
        try body.writer.splatByteAll('x', 200 * 1024);
        try body.writer.writeAll("\",\"extra\":{\"a\":[1,2,3]}}");
    }
    try body.writer.writeAll("]}");
    const bytes = body.written();

    var counter: PeakCounter = .{ .backing = std.testing.allocator };
    var arena_state = std.heap.ArenaAllocator.init(counter.allocator());
    defer arena_state.deinit();
    const projects = try parseWiped([]const Project, arena_state.allocator(), bytes, parseProjectsPage);
    try std.testing.expectEqual(@as(usize, 20), projects.len);
    try std.testing.expect(counter.peak < 3 * bytes.len);
}

test "createProject on a 409 returns the existing sandbox project" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        .{ .status = "409 Conflict", .body = "{\"error\":{\"code\":\"conflict\",\"message\":\"project exists\"}}" },
        .{ .status = "200 OK", .body = "{\"id\":\"prj_existing\",\"name\":\"fx-sandbox\"}" },
    } };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const project = try expectOk(Project, try createProject(arena_state.allocator(), link, "team_1"));
    server.close();
    try std.testing.expectEqualStrings("prj_existing", project.id);
    try std.testing.expectEqualStrings("POST /v11/projects?teamId=team_1 HTTP/1.1", server.line(0));
    try std.testing.expectEqualStrings("GET /v9/projects/fx-sandbox?teamId=team_1 HTTP/1.1", server.line(1));
}

test "createProject on a 200 returns the new project" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "200 OK", .body = "{\"id\":\"prj_new\",\"name\":\"fx-sandbox\",\"createdAt\":1}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const project = try expectOk(Project, try createProject(arena_state.allocator(), link, "team_1"));
    server.close();
    try std.testing.expectEqualStrings("prj_new", project.id);
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a 500 is a failed step with its status, and describe names the step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "500 Internal Server Error", .body = "{}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const outcome = try getUser(arena_state.allocator(), link);
    server.close();
    try expectFailed(User, outcome, "user", .{ .status = 500 });
    var text_buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("user: HTTP 500", describe(&text_buffer, outcome.failed));
}

/// A send deadline short enough that a held reply times out quickly in a test.
const test_deadline_ms: i64 = 300;
const user_reply: test_server.Reply = .{ .body = "{\"user\":{\"id\":\"user_fake_1\"}}" };
const status_503: test_server.Reply = .{ .status = "503 Service Unavailable", .body = "{}" };

fn shortDeadlineLink(origin_buffer: []u8, server: *test_server.Server, cancel: *std.atomic.Value(bool), capture: *credentials.CaptureTrace) !Link {
    try server.listen();
    try server.start();
    var link = linkTo(try originFor(origin_buffer, server.port()), cancel, capture.trace());
    link.request_deadline_ms = test_deadline_ms;
    return link;
}

test "a user check that times out once is sent again, and its second answer is the result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ .{ .mode = .hold }, user_reply } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    const user = try expectOk(User, try getUser(arena_state.allocator(), link));
    server.close();
    try std.testing.expectEqualStrings("user_fake_1", user.id);
    try std.testing.expectEqual(@as(usize, 2), server.servedCount());
    try std.testing.expectEqualStrings("GET /v2/user HTTP/1.1", server.line(1));
    try std.testing.expect(std.mem.find(u8, capture.captured(), "vercel request: step user, failed Timeout") != null);
    try std.testing.expect(std.mem.find(u8, capture.captured(), "vercel request: step user, send 2") != null);
}

test "a team or project lookup answered 503 once is sent again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{
        status_503,
        .{ .body = "{\"id\":\"team_1\",\"slug\":\"acme\",\"name\":\"Acme\"}" },
        status_503,
        .{ .body = "{\"id\":\"prj_1\",\"name\":\"fx-sandbox\"}" },
    } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    const team = try expectOk(Team, try getTeamBySlug(arena_state.allocator(), link, "acme"));
    const project = try expectOk(Project, try getProjectByName(arena_state.allocator(), link, team.id, sandbox_project_name));
    server.close();
    try std.testing.expectEqualStrings("team_1", team.id);
    try std.testing.expectEqualStrings("prj_1", project.id);
    try std.testing.expectEqual(@as(usize, 4), server.servedCount());
}

test "a GET that fails for a temporary reason twice is sent twice, not more, and keeps the last failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{status_503} };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    try expectFailed(User, try getUser(arena_state.allocator(), link), "user", .{ .status = 503 });
    server.close();
    try std.testing.expectEqual(@as(usize, 2), server.servedCount());
}

test "a POST that fails for a temporary reason is never sent again (R3.3)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ status_503, .{ .body = "{\"id\":\"prj_new\",\"name\":\"fx-sandbox\"}" } } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    try expectFailed(Project, try createProject(arena_state.allocator(), link, "team_1"), "create project", .{ .status = 503 });
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a POST that times out is never sent again (R3.3)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ .{ .mode = .hold }, .{ .body = "{\"id\":\"prj_new\",\"name\":\"fx-sandbox\"}" } } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    try expectFailed(Project, try createProject(arena_state.allocator(), link, "team_1"), "create project", .timeout);
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a sign-in failure is never sent again, even when the next answer would pass" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ .{ .status = "401 Unauthorized", .body = "{}" }, user_reply } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .rejected);
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

/// Sets the cancel flag when the first 503 is traced, so the cancel comes after the failed send
/// and before the wait for the next one.
const CancelOn503 = struct {
    cancel: *std.atomic.Value(bool),
    capture: *credentials.CaptureTrace,

    fn line(context: ?*anyopaque, text: []const u8) void {
        const self: *CancelOn503 = @ptrCast(@alignCast(context.?));
        self.capture.trace().write(text);
        if (std.mem.endsWith(u8, text, "status 503")) self.cancel.store(true, .seq_cst);
    }

    fn trace(self: *CancelOn503) credentials.Trace {
        return .{ .context = self, .line = line };
    }
};

test "a cancel after a temporary failure ends the call canceled, and nothing more is sent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ status_503, user_reply } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    var cancel_on_503: CancelOn503 = .{ .cancel = &cancel, .capture = &capture };
    link.trace = cancel_on_503.trace();
    const started_ms = io_mod.awakeMilliTimestamp();
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .canceled);
    // The cancel ends the wait at once, not after the whole pause (R2.4).
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms < setup_retry.retry_wait_ms);
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a cancel during the pause traces no second send, because none goes out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{ status_503, user_reply } };
    defer server.close();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var link = try shortDeadlineLink(&origin_buffer, &server, &cancel, &capture);
    var cancel_on_503: CancelOn503 = .{ .cancel = &cancel, .capture = &capture };
    link.trace = cancel_on_503.trace();
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .canceled);
    server.close();
    try std.testing.expectEqual(@as(usize, 1), server.servedCount());
    try std.testing.expect(std.mem.find(u8, capture.captured(), "vercel request: step user, status 503") != null);
    try std.testing.expect(std.mem.find(u8, capture.captured(), "send 2") == null);
}

test "only a lost connection or a timeout counts as no answer" {
    try std.testing.expectEqual(setup_retry.Result.no_answer, sendResult(error.Timeout));
    try std.testing.expectEqual(setup_retry.Result.no_answer, sendResult(error.TransportFailed));
    try std.testing.expectEqual(setup_retry.Result.stopped, sendResult(error.Cancelled));
    try std.testing.expectEqual(setup_retry.Result.stopped, sendResult(error.BodyTooLarge));
    try std.testing.expectEqual(setup_retry.Result.stopped, sendResult(error.InvalidPath));
    try std.testing.expectEqual(setup_retry.Result.stopped, sendResult(error.OutOfMemory));
    const answered: transport.Response = .{ .status = 503, .body = &.{} };
    try std.testing.expectEqual(setup_retry.Result{ .status = 503 }, sendResult(answered));
}

test "getUser with a cancel already set sends nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "200 OK", .body = "{}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(true);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    try std.testing.expect((try getUser(arena_state.allocator(), link)) == .canceled);
    server.close();
    try std.testing.expectEqual(@as(usize, 0), server.servedCount());
}

test "an empty slug, team id or name is refused without a request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var server: test_server.Server = .{ .replies = &.{.{ .status = "200 OK", .body = "{}" }} };
    try server.listen();
    defer server.close();
    try server.start();
    var origin_buffer: [64]u8 = undefined;
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    const link = linkTo(try originFor(&origin_buffer, server.port()), &cancel, capture.trace());
    const arena = arena_state.allocator();
    try expectFailed(Team, try getTeamBySlug(arena, link, ""), "team", .bad_reply);
    try expectFailed(Team, try getTeamBySlug(arena, link, "."), "team", .bad_reply);
    try expectFailed(Team, try getTeamBySlug(arena, link, ".."), "team", .bad_reply);
    try expectFailed([]const Project, try listProjects(arena, link, ""), "projects", .bad_reply);
    try expectFailed(Project, try getProjectByName(arena, link, "team_1", ""), "project", .bad_reply);
    try expectFailed(Project, try getProjectByName(arena, link, "team_1", "."), "project", .bad_reply);
    try expectFailed(Project, try getProjectByName(arena, link, "team_1", ".."), "project", .bad_reply);
    try expectFailed(Project, try getProjectByName(arena, link, "..", "web"), "project", .bad_reply);
    server.close();
    try std.testing.expectEqual(@as(usize, 0), server.servedCount());
}

test "escapeComponent escapes every byte outside the unreserved set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("a%2Fb%3Fc%23d%25e", try escapeComponent(arena, "a/b?c#d%e"));
    try std.testing.expectEqualStrings("AZaz09-._~", try escapeComponent(arena, "AZaz09-._~"));
    try std.testing.expectEqualStrings("%C3%A9%20x%26y%3Dz", try escapeComponent(arena, "é x&y=z"));
}

test "a path segment that is empty, . or .. is refused, and any other text is escaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", ".", ".." }) |segment| {
        try std.testing.expectError(error.UnsafePathSegment, pathSegment(arena, segment));
    }
    try std.testing.expectEqualStrings("...", try pathSegment(arena, "..."));
    try std.testing.expectEqualStrings(".a", try pathSegment(arena, ".a"));
    try std.testing.expectEqualStrings("a%2F..", try pathSegment(arena, "a/.."));
}

test "an id a reply gives for a path is refused when it is empty, . or .., and the problem names the field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ ".", ".." }) |text| {
        var problem: reply.Problem = .{};
        try std.testing.expectError(error.BadReply, idField(arena, .{ .string = text }, "session.id", max_id_bytes, &problem));
        try std.testing.expectEqualStrings("session.id is . or ..", try problem.describe(arena));
    }
    var empty: reply.Problem = .{};
    try std.testing.expectError(error.BadReply, idField(arena, .{ .string = "" }, "session.id", max_id_bytes, &empty));
    try std.testing.expectEqualStrings("session.id is empty", try empty.describe(arena));
    var fine: reply.Problem = .{};
    try std.testing.expectEqualStrings("sess_1", try idField(arena, .{ .string = "sess_1" }, "session.id", max_id_bytes, &fine));
}

test "describe names the step and the reason" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("teams: timed out", describe(&buffer, .{ .step = "teams", .reason = .timeout }));
    try std.testing.expectEqualStrings("teams: the request failed", describe(&buffer, .{ .step = "teams", .reason = .transport }));
    try std.testing.expectEqualStrings("teams: the reply was too large", describe(&buffer, .{ .step = "teams", .reason = .too_large }));
    try std.testing.expectEqualStrings("teams: unexpected reply", describe(&buffer, .{ .step = "teams", .reason = .bad_reply }));
    try std.testing.expectEqualStrings("teams: HTTP 503", describe(&buffer, .{ .step = "teams", .reason = .{ .status = 503 } }));
}

const reply_seeds = .{
    "A{\"user\":{\"id\":\"user_fake_1\",\"username\":\"fake-user\",\"email\":\"fake@example.com\"}}",
    "A{\"user\":{\"id\":\"user_fake_1\",\"defaultTeamId\":\"team_fake_1\"}}",
    "B{\"teams\":[{\"id\":\"team_fake_1\",\"slug\":\"fake-one\",\"name\":\"Fake One\"}],\"pagination\":{\"count\":1,\"next\":null}}",
    "B{\"teams\":[{\"id\":\"team_fake_2\",\"slug\":\"fake-two\",\"name\":\"Fake Two\"}],\"pagination\":{\"count\":1,\"next\":1700000000000}}",
    "C{\"projects\":[{\"id\":\"prj_fake_1\",\"name\":\"fake-web\",\"createdAt\":1700000000000}],\"pagination\":{\"count\":1,\"next\":null}}",
    "D{\"id\":\"prj_fake_2\",\"name\":\"fx-sandbox\",\"createdAt\":1700000000001}",
    "E{\"id\":\"team_fake_1\",\"slug\":\"fake-one\",\"name\":\"Fake One\"}",
};

fn expectBoundedId(id: []const u8) !void {
    try std.testing.expect(id.len > 0 and id.len <= max_id_bytes);
}

fn expectBoundedText(text: []const u8, max: usize) !void {
    try std.testing.expect(text.len > 0 and text.len <= max);
}

fn refusedOnly(err: ParseError) !void {
    return switch (err) {
        error.BadReply => {},
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The most bytes of an input that `fuzzSetupReply` reads. A saved input past it
/// reads as empty.
const vercel_setup_reply_buffer_bytes = transport.max_response_bytes + 1;

/// The first byte picks the parser (A user, B teams page, C projects page,
/// D project, E team, by the byte's value mod 5). The rest is the reply.
fn fuzzSetupReply(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.alloc(u8, vercel_setup_reply_buffer_bytes);
    const len = smith.slice(raw);
    if (len == 0) return;
    const body = raw[1..len];
    switch (raw[0] % 5) {
        0 => {
            const user = parseWiped(User, arena, body, parseUser) catch |err| return refusedOnly(err);
            try expectBoundedId(user.id);
            if (user.default_team_id) |team_id| try expectBoundedId(team_id);
        },
        1 => {
            const page = parseWiped(TeamsPage, arena, body, parseTeamsPage) catch |err| return refusedOnly(err);
            try std.testing.expect(page.teams.len <= max_reply_items);
            for (page.teams) |team| {
                try expectBoundedId(team.id);
                try expectBoundedText(team.slug, max_name_bytes);
                try expectBoundedText(team.name, max_name_bytes);
            }
            if (page.next) |next| try expectBoundedText(next, max_cursor_bytes);
        },
        2 => {
            const projects = parseWiped([]const Project, arena, body, parseProjectsPage) catch |err| return refusedOnly(err);
            try std.testing.expect(projects.len <= max_reply_items);
            for (projects) |project| {
                try expectBoundedId(project.id);
                try expectBoundedText(project.name, max_name_bytes);
            }
        },
        3 => {
            const project = parseWiped(Project, arena, body, parseProjectReply) catch |err| return refusedOnly(err);
            try expectBoundedId(project.id);
            try expectBoundedText(project.name, max_name_bytes);
        },
        4 => {
            const team = parseWiped(Team, arena, body, parseTeamReply) catch |err| return refusedOnly(err);
            try expectBoundedId(team.id);
            try expectBoundedText(team.slug, max_name_bytes);
            try expectBoundedText(team.name, max_name_bytes);
        },
        else => {},
    }
}

test "a setup API reply parses or is refused, and a parsed id is non-empty and bounded, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSetupReply, .{
        .corpus = &(@import("fuzz_seed").slices(reply_seeds) ++ @import("fuzz_corpus").vercel_setup_reply.*),
    });
}

test "every saved input of the vercel_setup_reply fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").vercel_setup_reply, vercel_setup_reply_buffer_bytes);
}
