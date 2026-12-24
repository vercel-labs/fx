//! The words of an MCP server's status, from its facts: the row that `/mcp`, its completions, `fx mcp list` and
//! `fx mcp show` say, the shorter row for a narrow column, the status line's words, and the `status` and `login`
//! of `--json`. Every surface takes them from here, so one fact has one word everywhere.
//!
//! Pure: the words depend only on the `Status` passed in. It does no I/O, reads no clock, and allocates only in
//! the arena it is given.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const runtime = @import("runtime.zig");
const login_words = @import("login_words.zig");
const display_width = @import("../shared/display_width.zig");
const temporary_statuses = @import("../../mcp/mcp.zig").tools.temporary_statuses;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Status = runtime.Status;

const separator = " · ";

/// A server's status in one word. Each tag is the `status` of `fx mcp list --json` and `fx mcp show --json`, which
/// `fx doctor` reads (`src/core/cli/doctor_probes.zig`).
const Word = enum {
    ready,
    idle,
    connecting,
    retrying,
    failed,
    needs_login,
    disabled,
    waiting_for_approval,
    rejected,
    not_supported,
    missing_env,
    invalid_env,

    fn text(word: Word) []const u8 {
        return switch (word) {
            .ready => "ready",
            .idle => "idle",
            .connecting => "connecting",
            .retrying => "retrying",
            .failed => "failed",
            .needs_login => "needs login",
            .disabled => "disabled",
            .waiting_for_approval => "waiting for approval",
            .rejected => "rejected",
            .not_supported => "not supported",
            .missing_env => "needs",
            .invalid_env => "can't use",
        };
    }

    /// Whether the server waits on the person: the status line names it, and `/mcp` lists it under "Needs attention".
    fn needsPerson(word: Word) bool {
        return switch (word) {
            .needs_login, .waiting_for_approval, .failed, .missing_env, .invalid_env => true,
            .ready, .idle, .connecting, .retrying, .disabled, .rejected, .not_supported => false,
        };
    }
};

/// Config's hold on a server wins over a login it needs; a login it needs wins over how it runs.
fn wordOf(s: Status) Word {
    if (s.needs_login and runsInEngine(s.state)) return .needs_login;
    return switch (s.state) {
        .idle => .idle,
        .connecting => .connecting,
        .ready => .ready,
        .retrying => .retrying,
        .failed => .failed,
        .disabled => .disabled,
        .waiting_for_approval => .waiting_for_approval,
        .rejected => .rejected,
        .unsupported => .not_supported,
        .missing_env => .missing_env,
        .invalid_env => .invalid_env,
    };
}

fn runsInEngine(state: runtime.State) bool {
    return switch (state) {
        .idle, .connecting, .ready, .retrying, .failed => true,
        .disabled, .waiting_for_approval, .rejected, .unsupported, .missing_env, .invalid_env => false,
    };
}

/// The status as a row says it: `ready · 3 tools`, `idle · 3 tools · starts on demand`, `idle · saved login`,
/// `needs $TOKEN`. Owned by `arena`.
pub fn row(arena: Allocator, s: Status) Allocator.Error![]const u8 {
    return write(arena, s, .whole);
}

/// `row` for a column `columns` wide: all of it, else the longest of the same facts in fewer words that fits, so a
/// cut never takes the word that says it. A refused list: `tool list refused`, `list refused`, `refused`, or
/// `unavailable (HTTP 503)`, `unavailable (503)`, `unavailable`. An idle server: `idle · 3 tools`, then `idle`. The
/// shortest when none fits; other rows have no shorter form, and the caller cuts them. Owned by `arena`.
pub fn fitted(arena: Allocator, s: Status, columns: usize) Allocator.Error![]const u8 {
    const whole = try row(arena, s);
    if (display_width.visibleWidth(whole) <= columns) return whole;
    var forms: [max_short_forms][]const u8 = undefined;
    const shorter = try shortForms(arena, s, &forms);
    if (shorter.len == 0) return whole;
    for (shorter) |form| if (display_width.visibleWidth(form) <= columns) return form;
    return shorter[shorter.len - 1];
}

/// The `status` of `--json`.
pub fn token(s: Status) []const u8 {
    return @tagName(wordOf(s));
}

/// The `login` of `--json`: `"saved"` for an idle server that holds a saved login, which no server took yet, else
/// null. The row says ` · saved login` in exactly these cases.
pub fn login(s: Status) ?[]const u8 {
    return if (holdsSavedLogin(s)) "saved" else null;
}

/// The `tools` count of `fx mcp list --json`: the count of a ready server once fx has a list of it or a refusal, and
/// of an idle one once fx knows its list; null otherwise.
pub fn toolCount(s: Status) ?usize {
    return switch (wordOf(s)) {
        .ready => if (countUnknown(s)) null else s.tools,
        .idle => if (s.tools_known) s.tools else null,
        else => null,
    };
}

/// The status line's words for a server that waits on the person: its row words, the reason a login is needed
/// included, `keeps failing` for one that retries and never got ready (`Status.keeps_failing`), or `command not
/// found` for an idle one whose command names no program (`Status.command_missing`). Null when it waits on no one.
pub fn attention(s: Status) ?Attention {
    if (!wordOf(s).needsPerson() and !keepsFailing(s) and !commandMissing(s)) return null;
    return .{ .status = s };
}

/// An idle server whose command names no program fx can find (`Status.command_missing`): the start it waits for
/// would fail, so the person hears of it before anything starts it.
fn commandMissing(s: Status) bool {
    return s.command_missing and wordOf(s) == .idle;
}

const command_missing_words = "command not found";

/// A server whose attempts since fx loaded its config failed and never made it ready, while fx waits to try
/// again or tries again (`Status.keeps_failing`). Its row still says `retrying` or `connecting`; only the status
/// line says it keeps failing. A login it needs, or config's hold on it, wins.
fn keepsFailing(s: Status) bool {
    const word = wordOf(s);
    return s.keeps_failing and (word == .retrying or word == .connecting);
}

pub const Attention = struct {
    status: Status,

    pub fn format(a: Attention, w: *Writer) Writer.Error!void {
        if (keepsFailing(a.status)) return w.writeAll("keeps failing");
        if (commandMissing(a.status)) return w.writeAll(command_missing_words);
        try writeWords(w, a.status, .whole);
    }
};

/// The row of a ready server with `tools` tools, for `fx doctor`, which reads only the count of the `fx mcp show`
/// it ran.
pub fn ready(tools: usize) Ready {
    return .{ .tools = tools };
}

pub const Ready = struct {
    tools: usize,

    pub fn format(r: Ready, w: *Writer) Writer.Error!void {
        try w.writeAll(Word.ready.text());
        try writeCount(w, r.tools);
    }
};

const Form = enum { whole, with_count };

fn write(arena: Allocator, s: Status, form: Form) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    writeWords(&out.writer, s, form) catch return error.OutOfMemory;
    return out.written();
}

fn writeWords(w: *Writer, s: Status, form: Form) Writer.Error!void {
    const word = wordOf(s);
    try w.writeAll(word.text());
    switch (word) {
        .ready => try writeReadyFacts(w, s),
        .idle => try writeIdleFacts(w, s, form),
        .missing_env, .invalid_env => if (s.missing) |name| try fmt_rt.print(w, " ${s}", .{name}) else try w.writeAll(" a variable"),
        .needs_login => if (login_words.rowWords(s.reason.kind)) |why| try fmt_rt.print(w, "{s}{s}", .{ separator, why }),
        else => {},
    }
}

/// `· 3 tools`, and a refused newest list: `· tool list refused` with no list served, else
/// `· 3 tools · newer list refused`. No count before fx has a list, since fx doesn't know it yet.
fn writeReadyFacts(w: *Writer, s: Status) Writer.Error!void {
    if (countUnknown(s)) return;
    if (s.tools_error == null) return writeCount(w, s.tools);
    if (s.tools == 0) return fmt_rt.print(w, "{s}{s}", .{ separator, faultText(s, .tool_list, .whole) });
    try writeCount(w, s.tools);
    try fmt_rt.print(w, "{s}{s}", .{ separator, faultText(s, .newer_list, .whole) });
}

/// `· 3 tools` once fx knows the list, `· starts on demand` for a server fx starts, or `· command not found` for one
/// whose command names no program, and `· saved login`.
fn writeIdleFacts(w: *Writer, s: Status, form: Form) Writer.Error!void {
    if (s.tools_known) try writeCount(w, s.tools);
    if (form == .with_count) return;
    if (commandMissing(s)) {
        try fmt_rt.print(w, "{s}{s}", .{ separator, command_missing_words });
    } else if (s.transport == .stdio) try fmt_rt.print(w, "{s}starts on demand", .{separator});
    if (holdsSavedLogin(s)) try fmt_rt.print(w, "{s}saved login", .{separator});
}

/// A ready server that fx has no list of yet (`Status.tools_known`): its `tools` says 0 only because no list came,
/// whether the first one is on its way, its page failed, or fx only heard the shared owner's answer. A refused list
/// is what fx knows.
fn countUnknown(s: Status) bool {
    return !s.tools_known and s.tools == 0 and s.tools_error == null;
}

fn writeCount(w: *Writer, tools: usize) Writer.Error!void {
    try fmt_rt.print(w, "{s}{d} tool{s}", .{ separator, tools, if (tools == 1) "" else "s" });
}

fn holdsSavedLogin(s: Status) bool {
    return wordOf(s) == .idle and s.signed_in;
}

const max_short_forms = 4;

/// The shorter forms of `s`'s row, longest first; none for a row that has no shorter form.
fn shortForms(arena: Allocator, s: Status, forms: *[max_short_forms][]const u8) Allocator.Error![]const []const u8 {
    switch (wordOf(s)) {
        .idle => {
            // The missing command is the fact that matters, so every shorter form keeps it.
            if (commandMissing(s)) {
                forms[0] = command_missing_words;
                forms[1] = "not found";
                return forms[0..2];
            }
            var n: usize = 0;
            if (s.tools_known) {
                forms[n] = try write(arena, s, .with_count);
                n += 1;
            }
            forms[n] = Word.idle.text();
            return forms[0 .. n + 1];
        },
        .ready => {
            if (s.tools_error == null) return forms[0..0];
            forms[0] = if (s.tools == 0) faultText(s, .tool_list, .whole) else faultText(s, .newer_list, .whole);
            if (s.tools_unavailable == 0) {
                forms[1] = "list refused";
                forms[2] = "refused";
                return forms[0..3];
            }
            forms[1] = faultText(s, .none, .whole);
            forms[2] = faultText(s, .none, .number);
            forms[3] = faultText(s, .none, .bare);
            return forms[0..4];
        },
        else => return forms[0..0],
    }
}

/// What a refused tool list is called, by the kind of answer, behind `subject`: "refused", or, for a status that says
/// the server can't answer now (`mcp.tools.temporary_statuses`), "unavailable (HTTP n)", or in fewer words
/// "unavailable (n)" and "unavailable". Spelled out at compile time.
fn faultText(s: Status, comptime subject: enum { none, tool_list, newer_list }, comptime form: enum { whole, number, bare }) []const u8 {
    const lead = switch (subject) {
        .none => "",
        .tool_list => "tool list ",
        .newer_list => "newer list ",
    };
    if (s.tools_unavailable == 0) return lead ++ "refused";
    inline for (temporary_statuses) |status| {
        if (s.tools_unavailable == status) return lead ++ switch (form) {
            .whole => std.fmt.comptimePrint("unavailable (HTTP {d})", .{status}),
            .number => std.fmt.comptimePrint("unavailable ({d})", .{status}),
            .bare => "unavailable",
        };
    }
    return lead ++ "unavailable";
}

const testing = std.testing;

const http: Status = .{ .name = "web", .source = .profile, .transport = .http, .state = .idle };
const stdio: Status = .{ .name = "run", .source = .profile, .transport = .stdio, .state = .idle };

fn with(base: Status, change: anytype) Status {
    var s = base;
    inline for (@typeInfo(@TypeOf(change)).@"struct".field_names) |name| @field(s, name) = @field(change, name);
    return s;
}

const refused_words = "the server answered the list with HTTP 403";
const unavailable_words = "the server answered the list with HTTP 503, which is temporary";

test "each status has one row, one JSON status, a login only when idle with one saved, and a count only when fx knows the list" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { s: Status, row: []const u8, token: []const u8, login: ?[]const u8 = null, tools: ?usize = null };
    const cases = [_]Case{
        // Connected and listed: the count of the list fx serves.
        .{ .s = with(stdio, .{ .state = .ready, .tools = 3, .tools_known = true }), .row = "ready · 3 tools", .token = "ready", .tools = 3 },
        .{ .s = with(http, .{ .state = .ready, .tools = 1, .tools_known = true }), .row = "ready · 1 tool", .token = "ready", .tools = 1 },
        .{ .s = with(http, .{ .state = .ready, .tools = 0, .tools_known = true }), .row = "ready · 0 tools", .token = "ready", .tools = 0 },
        // The first list is on its way: fx doesn't know the count yet, so it says none.
        .{ .s = with(stdio, .{ .state = .ready, .tools_pending = true }), .row = "ready", .token = "ready" },
        // No list came and none is on its way here: the shared owner's answer to `fx mcp list` while its first list
        // loads, a first list whose page failed, or a server that came back after a crash mid-list.
        .{ .s = with(stdio, .{ .state = .ready }), .row = "ready", .token = "ready" },
        .{ .s = with(http, .{ .state = .ready }), .row = "ready", .token = "ready" },
        // A refused first list stays what fx knows while it lists again.
        .{ .s = with(http, .{ .state = .ready, .tools_pending = true, .tools_error = refused_words }), .row = "ready · tool list refused", .token = "ready", .tools = 0 },
        // fx refused the newest list: the refusal keeps its facts.
        .{ .s = with(http, .{ .state = .ready, .tools_error = refused_words }), .row = "ready · tool list refused", .token = "ready", .tools = 0 },
        .{ .s = with(http, .{ .state = .ready, .tools = 3, .tools_known = true, .tools_error = refused_words }), .row = "ready · 3 tools · newer list refused", .token = "ready", .tools = 3 },
        .{ .s = with(http, .{ .state = .ready, .tools_error = unavailable_words, .tools_unavailable = 503 }), .row = "ready · tool list unavailable (HTTP 503)", .token = "ready", .tools = 0 },
        .{ .s = with(http, .{ .state = .ready, .tools = 3, .tools_known = true, .tools_error = unavailable_words, .tools_unavailable = 503 }), .row = "ready · 3 tools · newer list unavailable (HTTP 503)", .token = "ready", .tools = 3 },
        // Not connected, and fx connects on demand: never started, stopped while idle, or kept in the shared owner.
        .{ .s = stdio, .row = "idle · starts on demand", .token = "idle" },
        .{ .s = with(stdio, .{ .tools = 3, .tools_known = true }), .row = "idle · 3 tools · starts on demand", .token = "idle", .tools = 3 },
        .{ .s = with(stdio, .{ .tools = 1, .tools_known = true }), .row = "idle · 1 tool · starts on demand", .token = "idle", .tools = 1 },
        // A list of no tools is a known list.
        .{ .s = with(stdio, .{ .tools_known = true }), .row = "idle · 0 tools · starts on demand", .token = "idle", .tools = 0 },
        // fx found no program for its command (`Status.command_missing`): that fact takes the place of starting on demand.
        .{ .s = with(stdio, .{ .command_missing = true }), .row = "idle · command not found", .token = "idle" },
        .{ .s = with(stdio, .{ .command_missing = true, .tools = 3, .tools_known = true }), .row = "idle · 3 tools · command not found", .token = "idle", .tools = 3 },
        .{ .s = http, .row = "idle", .token = "idle" },
        .{ .s = with(http, .{ .tools = 3, .tools_known = true }), .row = "idle · 3 tools", .token = "idle", .tools = 3 },
        // A saved login is a fact next to idle, and a field of its own in JSON.
        .{ .s = with(http, .{ .signed_in = true }), .row = "idle · saved login", .token = "idle", .login = "saved" },
        .{ .s = with(http, .{ .signed_in = true, .tools = 2, .tools_known = true }), .row = "idle · 2 tools · saved login", .token = "idle", .login = "saved", .tools = 2 },
        // Once the server took the login it is ready, and the login is no longer only saved.
        .{ .s = with(http, .{ .state = .ready, .signed_in = true, .tools = 2, .tools_known = true }), .row = "ready · 2 tools", .token = "ready", .tools = 2 },
        .{ .s = with(http, .{ .state = .connecting, .signed_in = true }), .row = "connecting", .token = "connecting" },
        .{ .s = with(stdio, .{ .state = .connecting }), .row = "connecting", .token = "connecting" },
        .{ .s = with(stdio, .{ .state = .retrying, .tools = 2, .tools_known = true }), .row = "retrying", .token = "retrying" },
        .{ .s = with(stdio, .{ .state = .failed }), .row = "failed", .token = "failed" },
        // A login the server refused is not a saved one, whatever the flag says.
        .{ .s = with(http, .{ .needs_login = true, .signed_in = true, .tools = 2, .tools_known = true }), .row = "needs login", .token = "needs_login" },
        .{ .s = with(http, .{ .state = .ready, .needs_login = true, .tools = 1 }), .row = "needs login", .token = "needs_login" },
        // Why it needs one, in a few words; the JSON status stays one token.
        .{ .s = with(http, .{ .needs_login = true, .reason = login_words.Reason{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 } }), .row = "needs login · renewal refused", .token = "needs_login" },
        .{ .s = with(http, .{ .needs_login = true, .reason = login_words.Reason{ .kind = .login_refused, .code = "invalid_token" } }), .row = "needs login · login refused", .token = "needs_login" },
        .{ .s = with(http, .{ .state = .ready, .needs_login = true, .reason = login_words.Reason{ .kind = .more_scopes } }), .row = "needs login · more access needed", .token = "needs_login" },
        // Config holds these back: their words win over a login.
        .{ .s = with(stdio, .{ .state = .disabled }), .row = "disabled", .token = "disabled" },
        .{ .s = with(stdio, .{ .state = .waiting_for_approval }), .row = "waiting for approval", .token = "waiting_for_approval" },
        .{ .s = with(stdio, .{ .state = .rejected }), .row = "rejected", .token = "rejected" },
        .{ .s = with(http, .{ .state = .unsupported }), .row = "not supported", .token = "not_supported" },
        .{ .s = with(http, .{ .state = .missing_env, .missing = "TOKEN", .needs_login = true, .signed_in = true }), .row = "needs $TOKEN", .token = "missing_env" },
        .{ .s = with(http, .{ .state = .invalid_env, .missing = "TOKEN" }), .row = "can't use $TOKEN", .token = "invalid_env" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s} state={t} row={s}\n", .{ @tagName(case.s.transport), case.s.state, case.row });
        try testing.expectEqualStrings(case.row, try row(a, case.s));
        try testing.expectEqualStrings(case.token, token(case.s));
        try testing.expectEqual(case.login, login(case.s));
        try testing.expectEqual(case.tools, toolCount(case.s));
    }
}

test "no status says not started, and no JSON status is not_started or saved_login" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (std.enums.values(runtime.State)) |state| {
        for ([_]Status{ http, stdio }) |base| {
            for ([_]bool{ false, true }) |needs_login| for ([_]bool{ false, true }) |signed_in| for ([_]bool{ false, true }) |known| {
                const s = with(base, .{ .state = state, .needs_login = needs_login, .signed_in = signed_in, .tools_known = known, .tools = 2 });
                const words = try row(a, s);
                try testing.expect(std.mem.find(u8, words, "not started") == null);
                try testing.expect(!std.mem.eql(u8, token(s), "not_started") and !std.mem.eql(u8, token(s), "saved_login"));
                // The words a row says for a saved login, and JSON's login field, are one fact.
                try testing.expectEqual(std.mem.find(u8, words, "saved login") != null, login(s) != null);
            };
        }
    }
}

test "a row too wide for its column says the same facts in fewer words, the shortest when none fits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const idle_three = with(stdio, .{ .tools = 3, .tools_known = true });
    const saved_three = with(http, .{ .signed_in = true, .tools = 3, .tools_known = true });
    const none = with(http, .{ .state = .ready, .tools_error = unavailable_words, .tools_unavailable = 503 });
    const older = with(none, .{ .tools = 3, .tools_known = true });
    const refused = with(http, .{ .state = .ready, .tools_error = refused_words });
    const older_refused = with(refused, .{ .tools = 3, .tools_known = true });
    const cases = [_]struct { s: Status, columns: usize, want: []const u8 }{
        // Columns, not bytes: the separator is one column of two bytes.
        .{ .s = idle_three, .columns = 33, .want = "idle · 3 tools · starts on demand" },
        .{ .s = idle_three, .columns = 32, .want = "idle · 3 tools" },
        .{ .s = idle_three, .columns = 14, .want = "idle · 3 tools" },
        .{ .s = idle_three, .columns = 13, .want = "idle" },
        .{ .s = idle_three, .columns = 2, .want = "idle" },
        .{ .s = stdio, .columns = 23, .want = "idle · starts on demand" },
        .{ .s = stdio, .columns = 22, .want = "idle" },
        .{ .s = saved_three, .columns = 28, .want = "idle · 3 tools · saved login" },
        .{ .s = saved_three, .columns = 27, .want = "idle · 3 tools" },
        .{ .s = none, .columns = 40, .want = "ready · tool list unavailable (HTTP 503)" },
        .{ .s = none, .columns = 39, .want = "tool list unavailable (HTTP 503)" },
        .{ .s = none, .columns = 31, .want = "unavailable (HTTP 503)" },
        .{ .s = none, .columns = 21, .want = "unavailable (503)" },
        .{ .s = none, .columns = 16, .want = "unavailable" },
        .{ .s = none, .columns = 5, .want = "unavailable" },
        .{ .s = older, .columns = 40, .want = "newer list unavailable (HTTP 503)" },
        .{ .s = refused, .columns = 25, .want = "ready · tool list refused" },
        .{ .s = refused, .columns = 24, .want = "tool list refused" },
        .{ .s = refused, .columns = 16, .want = "list refused" },
        .{ .s = refused, .columns = 11, .want = "refused" },
        .{ .s = older_refused, .columns = 20, .want = "newer list refused" },
        // The missing command is the fact a cut keeps.
        .{ .s = with(stdio, .{ .command_missing = true }), .columns = 24, .want = "idle · command not found" },
        .{ .s = with(stdio, .{ .command_missing = true }), .columns = 23, .want = "command not found" },
        .{ .s = with(idle_three, .{ .command_missing = true }), .columns = 33, .want = "command not found" },
        .{ .s = with(stdio, .{ .command_missing = true }), .columns = 9, .want = "not found" },
        .{ .s = with(stdio, .{ .command_missing = true }), .columns = 2, .want = "not found" },
        // Other words have no shorter form: the caller cuts them.
        .{ .s = with(stdio, .{ .state = .connecting }), .columns = 4, .want = "connecting" },
        .{ .s = with(stdio, .{ .state = .ready, .tools = 12, .tools_known = true }), .columns = 4, .want = "ready · 12 tools" },
    };
    for (cases) |case| {
        errdefer std.debug.print("columns={d} want={s}\n", .{ case.columns, case.want });
        try testing.expectEqualStrings(case.want, try fitted(a, case.s, case.columns));
    }
}

test "the status line says the row words of a server that waits on the person, with why it needs a login" {
    const cases = [_]struct { s: Status, want: ?[]const u8 }{
        .{ .s = with(stdio, .{ .state = .waiting_for_approval }), .want = "waiting for approval" },
        .{ .s = with(stdio, .{ .state = .failed }), .want = "failed" },
        .{ .s = with(http, .{ .state = .missing_env, .missing = "TOKEN" }), .want = "needs $TOKEN" },
        .{ .s = with(http, .{ .state = .invalid_env, .missing = "TOKEN" }), .want = "can't use $TOKEN" },
        .{ .s = with(http, .{ .needs_login = true }), .want = "needs login" },
        .{ .s = with(http, .{ .needs_login = true, .reason = login_words.Reason{ .kind = .refresh_refused, .code = "invalid_grant" } }), .want = "needs login · renewal refused" },
        .{ .s = with(http, .{ .needs_login = true, .reason = login_words.Reason{ .kind = .login_refused, .code = "invalid_token" } }), .want = "needs login · login refused" },
        .{ .s = with(http, .{ .needs_login = true, .reason = login_words.Reason{ .kind = .more_scopes } }), .want = "needs login · more access needed" },
        .{ .s = with(stdio, .{ .state = .ready, .tools = 1 }), .want = null },
        .{ .s = with(stdio, .{ .tools = 1, .tools_known = true }), .want = null },
        .{ .s = with(http, .{ .signed_in = true }), .want = null },
        .{ .s = with(stdio, .{ .state = .connecting }), .want = null },
        .{ .s = with(stdio, .{ .state = .retrying }), .want = null },
        // Its command names no program fx can find, so the start it waits for would fail.
        .{ .s = with(stdio, .{ .command_missing = true }), .want = "command not found" },
        .{ .s = with(stdio, .{ .command_missing = true, .tools = 3, .tools_known = true }), .want = "command not found" },
        // It retries and no attempt made it ready since fx loaded its config.
        .{ .s = with(stdio, .{ .state = .retrying, .keeps_failing = true }), .want = "keeps failing" },
        .{ .s = with(http, .{ .state = .retrying, .keeps_failing = true, .needs_login = true }), .want = "needs login" },
        .{ .s = with(stdio, .{ .state = .connecting, .keeps_failing = true }), .want = "keeps failing" },
        .{ .s = with(stdio, .{ .state = .disabled, .keeps_failing = true }), .want = null },
        .{ .s = with(stdio, .{ .state = .disabled }), .want = null },
        .{ .s = with(stdio, .{ .state = .rejected }), .want = null },
        .{ .s = with(http, .{ .state = .unsupported }), .want = null },
    };
    var buf: [64]u8 = undefined;
    for (cases) |case| {
        const said: ?[]const u8 = if (attention(case.s)) |words| try std.mem.print(&buf, "{f}", .{words}) else null;
        if (case.want) |want| try testing.expectEqualStrings(want, said orelse "") else try testing.expect(said == null);
    }
}

test "the status line's words for a server are its row words, but for one that keeps failing or whose command fx cannot find" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (std.enums.values(runtime.State)) |state| for ([_]bool{ false, true }) |needs_login| for (std.enums.values(login_words.Reason.Kind)) |kind| {
        const s = with(http, .{ .state = state, .needs_login = needs_login, .missing = "TOKEN", .reason = login_words.Reason{ .kind = kind } });
        const words = attention(s) orelse continue;
        try testing.expectEqualStrings(try row(a, s), try a.print("{f}", .{words}));
    };
}

test "doctor's line for a checked server is the row of a ready one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]usize{ 0, 1, 3000 }) |n| {
        try testing.expectEqualStrings(try row(a, with(stdio, .{ .state = .ready, .tools = n, .tools_known = true })), try a.print("{f}", .{ready(n)}));
    }
}
