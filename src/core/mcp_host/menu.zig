//! The `/mcp` menu's logic: fx's picker
//! showing servers. A server's actions are choices that run the `/mcp`
//! verbs, so the menu adds nothing of its own. Pure: the shell's state owns
//! one, and the footer draws it.
//!
//! TLA+ model: `tests/tla/mcp_host/HostLifecycle.tla`.

const std = @import("std");
const builtin = @import("builtin");
const fmt_rt = @import("../shared/fmt_rt.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const runtime = @import("runtime.zig");
const status_words = @import("status_words.zig");
const menu_selection = @import("menu_selection.zig");

const Selection = menu_selection.Selection;
pub const Item = menu_selection.Item;

pub const Screen = enum { list, server, confirm };

pub const Choice = enum {
    login,
    logout,
    approve,
    reject,
    remove,

    pub fn label(c: Choice) []const u8 {
        return switch (c) {
            .login => "Log in",
            .logout => "Log out",
            .approve => "Approve",
            .reject => "Reject",
            .remove => "Remove",
        };
    }

    /// The `/mcp` verb it runs.
    pub fn verb(c: Choice) []const u8 {
        return @tagName(c);
    }

    /// Remove, approve, and reject ask first; login and logout are quick to undo.
    fn asks(c: Choice) bool {
        return switch (c) {
            .remove, .approve, .reject => true,
            .login, .logout => false,
        };
    }

    /// Remove and Reject ask on the choice's own row, with yes and no. An
    /// approval keeps its own screen: it shows everything it trusts.
    pub fn asksOnRow(c: Choice) bool {
        return c == .remove or c == .reject;
    }
};

/// One server as the menu shows it; borrowed from the host's snapshot.
pub const Row = struct {
    status: runtime.Status,
    /// What it connects to or runs: what an approval trusts.
    target: ?[]const u8 = null,
};

/// The menu's rows, one for each status of one snapshot (`Runtime.statusesNow`), in `a`. Each row's target comes
/// with its status, so a reload that changes the server list between two reads never pairs a status with another
/// server, or crashes on lists of unequal length.
pub fn rowsOf(a: std.mem.Allocator, statuses: []const runtime.Status) std.mem.Allocator.Error![]const Row {
    const out = try a.alloc(Row, statuses.len);
    for (statuses, out) |status, *row| row.* = .{ .status = status, .target = status.target };
    return out;
}

/// The words of the `/mcp` command a choice runs on a server, after `/mcp`:
/// the verb, for Remove the file it edits, and the server's name. Used only
/// for display hints shown on the server's screen (`commandOf`); dispatch
/// passes `Run` without re-parsing words.
pub const Command = struct {
    buf: [3][]const u8 = undefined,
    len: usize = 0,

    pub fn words(c: *const Command) []const []const u8 {
        return c.buf[0..c.len];
    }

    fn add(c: *Command, word: []const u8) void {
        c.buf[c.len] = word;
        c.len += 1;
    }
};

/// The command `choice` runs on `row`. Remove names the file the server
/// comes from, which its question names too, so it removes that entry also
/// when both files have the server.
pub fn commandOf(choice: Choice, row: Row) Command {
    var c: Command = .{};
    c.add(choice.verb());
    if (choice == .remove) switch (row.status.source) {
        .profile => c.add("--global"),
        .workspace => c.add("--project"),
        .acp => {},
    };
    c.add(row.status.name);
    return c;
}

pub const max_choices = 4;

/// The choices a server offers: its next step first, Remove last.
pub fn choices(row: Row, out: *[max_choices]Choice) []const Choice {
    const s = row.status;
    const project = s.source == .workspace;
    var n: usize = 0;
    if (s.state == .waiting_for_approval or s.state == .rejected) {
        out[n] = .approve;
        n += 1;
    } else if (s.needs_login) {
        out[n] = .login;
        n += 1;
    }
    if (s.signed_in and s.state != .waiting_for_approval and s.state != .rejected) {
        out[n] = .logout;
        n += 1;
    }
    if (project and s.state != .rejected) {
        out[n] = .reject;
        n += 1;
    }
    out[n] = .remove;
    n += 1;
    return out[0..n];
}

/// Servers match by name, as fx's other menus match, and the list keeps its
/// own order (`fuzzy_match.Filter`); an empty filter keeps everything.
const ServerMatches = struct {
    rows: []const Row,
    filter: []const u8,

    pub fn matchAt(self: ServerMatches, position: usize) ?fuzzy_match.Match {
        return fuzzy_match.match(self.filter, &.{.{ .text = self.rows[position].status.name }});
    }
};

/// What the menu knows of the open server's tools.
pub const Tools = union(enum) {
    loading,
    needs_login,
    needs_approval,
    failed: []const u8,
    ready: []const Tool,
};

pub const Tool = struct { name: []const u8, description: []const u8 };

/// A tool matches by its name or by the words of what it says it does, so a
/// terse name is still found.
const ToolMatches = struct {
    tools: []const Tool,
    filter: []const u8,

    pub fn matchAt(self: ToolMatches, position: usize) ?fuzzy_match.Match {
        const t = self.tools[position];
        return fuzzy_match.match(self.filter, &.{ .{ .text = t.name }, .{ .text = t.description, .kind = .text } });
    }
};

fn toolFilter(tools: []const Tool, filter: []const u8) fuzzy_match.Filter(ToolMatches) {
    return .init(.{ .tools = tools, .filter = filter }, tools.len);
}

/// How many tools `filter` keeps.
fn toolCount(tools: Tools, filter: []const u8) usize {
    const all = switch (tools) {
        .ready => |t| t,
        else => return 0,
    };
    return toolFilter(all, filter).count();
}

/// The `n`th tool `filter` keeps.
pub fn nthTool(tools: []const Tool, filter: []const u8, n: usize) ?Tool {
    return tools[toolFilter(tools, filter).at(n) orelse return null];
}

/// A server's screen below its title: its facts and a blank, its choices,
/// then a blank and either the tools' heading and the tools, or one line
/// saying why there are none.
pub const Layout = struct {
    lead: usize,
    choices: usize,
    gap: usize,
    tools: usize,
    /// Lines the screen shows below its title.
    window: usize,
    /// While a sign-in waits for the browser: its address, wrapped, after
    /// the heading. Nothing there is selectable.
    waiting: usize = 0,
    /// Whether a tool filter is typed.
    filtering: bool = false,

    pub fn lines(l: Layout) usize {
        return l.lead + l.choices + l.gap + l.waiting + l.tools;
    }

    /// The line the item at place `at` among the choices, then the tools,
    /// is on.
    fn line(l: Layout, at: usize) usize {
        return if (at < l.choices) l.lead + at else l.lead + l.choices + l.gap + l.waiting + (at - l.choices);
    }

    fn counts(l: Layout) menu_selection.Counts {
        return .{ .choices = l.choices, .tools = l.tools, .filtering = l.filtering };
    }

    /// What the screen draws selected for `s`, and Enter acts on; null when
    /// nothing is, as while a tool filter keeps no tool.
    pub fn selected(l: Layout, s: Selection) ?Item {
        return menu_selection.selected(menu_selection.fit(s, l.counts()), l.counts());
    }

    /// Where `s` is among the choices, then the tools.
    fn position(l: Layout, s: Selection) usize {
        return menu_selection.position(menu_selection.fit(s, l.counts()), l.counts());
    }

    /// Content lines a screen `window` lines tall shows. One that scrolls
    /// keeps a row for the count of what's below, but never for a line the
    /// selection needs.
    pub fn shownIn(l: Layout, window: usize) usize {
        return if (l.lines() <= window) l.lines() else @max(window -| 1, 1);
    }

    /// The first line a screen `window` lines tall shows after it showed
    /// `top` first: the place of `s` stays in view, and the first choice
    /// brings the facts back where they fit above it. The menu's moves and
    /// the panel's draw both read it, so they never disagree.
    pub fn scrollTop(l: Layout, top: usize, s: Selection, window: usize) usize {
        if (l.lines() <= window) return 0;
        const shown_lines = l.shownIn(window);
        const place = l.position(s);
        const at = l.line(place);
        if (place == 0 and at < shown_lines) return 0;
        var first = top;
        if (at < first) first = at;
        if (at >= first + shown_lines) first = at + 1 - shown_lines;
        return @min(first, l.lines() - shown_lines);
    }
};

/// Whether a server's screen shows its last error; a login it needs is
/// already its status.
fn showsError(row: Row) bool {
    return row.status.last_error != null and !row.status.needs_login;
}

/// The tools as the screen tells them: a server that needs a login or an
/// approval says so, rather than as a failure, even while a load is still on
/// its way.
pub fn toolsFor(row: Row, tools: Tools) Tools {
    if (tools == .ready) return tools;
    if (row.status.state == .waiting_for_approval) return .needs_approval;
    return if (row.status.needs_login) .needs_login else tools;
}

/// A server's screen with `filter` typed, which narrows its tools.
pub fn serverLayout(row: Row, tools: Tools, filter: []const u8, window: usize) Layout {
    var buf: [max_choices]Choice = undefined;
    return .{
        // http or runs, file, status, protocol when known, and error when
        // there is one; then a blank.
        .lead = 3 + @as(usize, @intFromBool(row.status.version != null)) + @intFromBool(row.status.dropped.total() > 0) + @intFromBool(showsError(row)) + 1,
        .choices = choices(row, &buf).len,
        // A blank, then the heading or the reason there are no tools.
        .gap = 2,
        .tools = toolCount(tools, filter),
        .window = window,
        .filtering = filter.len > 0,
    };
}

pub const name_capacity = 256;

pub const State = struct {
    active: bool = false,
    screen: Screen = .list,
    selected_len: usize = 0,
    selected_buf: [name_capacity]u8 = undefined,
    /// On a server's screen: the selected choice or tool
    /// (`menu_selection.zig`), and the first line shown.
    selection: Selection = .{},
    top: usize = 0,
    /// The lines a server's screen shows below its title: `server_window`,
    /// or fewer when the terminal is short. A move keeps the selection in
    /// view in these lines, as the panel draws them.
    window: usize = server_window,
    confirm: ?Choice = null,
    confirm_fingerprint: ?[64]u8 = null,
    /// On a question asked on its row: "no" is chosen instead of "yes".
    answer_no: bool = false,
    /// The list's filter, kept while a server's screen filters its tools.
    list_filter_len: usize = 0,
    list_filter_buf: [name_capacity]u8 = undefined,

    /// The selected server, kept by name so a reload doesn't move it.
    pub fn selectedName(s: *const State) []const u8 {
        return s.selected_buf[0..s.selected_len];
    }

    pub fn listFilter(s: *const State) []const u8 {
        return s.list_filter_buf[0..s.list_filter_len];
    }

    /// Keeps the list's filter, up to `name_capacity` bytes and never
    /// inside a character.
    pub fn keepListFilter(s: *State, filter: []const u8) void {
        var n = @min(filter.len, name_capacity);
        while (n > 0 and n < filter.len and filter[n] & 0xC0 == 0x80) n -= 1;
        s.list_filter_len = n;
        @memcpy(s.list_filter_buf[0..n], filter[0..n]);
    }

    fn select(s: *State, name: []const u8) void {
        s.selected_len = @min(name.len, name_capacity);
        @memcpy(s.selected_buf[0..s.selected_len], name[0..s.selected_len]);
    }

    /// Where the selection is in `rows`; the first row when it isn't there.
    pub fn selectedIndex(s: *const State, rows: []const Row) ?usize {
        if (rows.len == 0) return null;
        for (rows, 0..) |r, i| if (std.mem.eql(u8, r.status.name, s.selectedName())) return i;
        return 0;
    }
};

/// ← and → only choose between yes and no on a question asked on its row.
pub const Key = enum { up, down, left, right, enter, escape };

/// A confirmed menu choice on one server, dispatched as typed data.
pub const Run = struct {
    choice: Choice,
    server: []const u8,
    source: @FieldType(runtime.Status, "source"),
    confirm_fingerprint: ?[64]u8 = null,
};

pub const Effect = union(enum) {
    none,
    close,
    /// A server opened: load its tools.
    open: []const u8,
    /// Back to the list: its tools aren't needed any more.
    back,
    /// A choice ran on the open server. Dispatched as typed data without
    /// re-parsing words.
    run: Run,
};

pub const View = struct {
    /// The servers the list shows, after the filter: the ones that need
    /// attention, then the ones that work, each by name. The list opens on
    /// its first row, so on what needs the user when anything does.
    rows: []const Row,
    /// How many of `rows`, from the first, need attention.
    attention_len: usize = 0,
    /// The open server, found by name among all servers; null once it's gone.
    open: ?Row = null,
    layout: Layout = .{ .lead = 0, .choices = 0, .gap = 0, .tools = 0, .window = 1 },
};

/// The lines a server's screen has below its title: the inline panel's 13
/// rows less the title. That fits `http`, `file`, `status`, a blank, two
/// choices, a blank, and a waiting sign-in's heading with four rows of
/// address. A shorter panel shows fewer, its `State.window`.
pub const server_window: usize = 12;

/// The servers the list keeps with `filter` typed, by their place in `rows`.
pub fn listKeeps(rows: []const Row, filter: []const u8) fuzzy_match.Filter(ServerMatches) {
    return .init(.{ .rows = rows, .filter = filter }, rows.len);
}

/// What `s` shows of `rows` with `filter` typed, the list's rows going into
/// `buf`. On a server's screen `filter` narrows its tools instead. The keys
/// and the screen must see the same list, so `buf` holds every row, or none
/// when the caller wants only the open server.
pub fn viewOf(s: *const State, rows: []const Row, filter: []const u8, tools: Tools, buf: []Row) View {
    var n: usize = 0;
    var open_row: ?Row = null;
    var attention_len: usize = 0;
    const servers = listKeeps(rows, filter);
    // The servers that need attention first, then the ones that work, each
    // group by name.
    for ([_]bool{ true, false }) |attention_pass| {
        if (!attention_pass) attention_len = n;
        const group_start = n;
        for (rows, 0..) |r, position| {
            if (needsAttention(r.status) != attention_pass) continue;
            if (s.screen != .list and std.mem.eql(u8, r.status.name, s.selectedName())) open_row = r;
            if (n == buf.len or !servers.keeps(position)) continue;
            buf[n] = r;
            n += 1;
        }
        sort_utils.sort(Row, buf[group_start..n], {}, byName);
    }
    var v: View = .{ .rows = buf[0..n], .attention_len = attention_len, .open = open_row };
    if (open_row) |r| v.layout = serverLayout(r, tools, filter, s.window);
    return v;
}

/// Alphabetical, ignoring case, like a directory listing.
fn byName(_: void, a: Row, b: Row) bool {
    if (builtin.is_test) test_name_compares += 1;
    return std.ascii.lessThanIgnoreCase(a.status.name, b.status.name);
}

/// Test builds only: how many times `byName` compared two servers.
var test_name_compares: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// A new tool filter on a server's screen selects the first tool it keeps,
/// and nothing while it keeps none, so Enter can't run a choice by surprise;
/// with no filter the selection goes back to the first choice.
pub fn filterChanged(s: *State, view: View) void {
    if (s.screen != .server) return;
    const l = view.layout;
    s.selection = menu_selection.filtered(l.counts());
    s.top = 0;
    keepVisible(s, l);
}

pub fn open(s: *State) void {
    s.* = .{ .active = true };
}

/// Keeps a server's screen valid after its choices or tools changed, or
/// after the server went away.
pub fn settle(s: *State, view: View) Effect {
    if (s.screen == .list) return .none;
    if (view.open == null) {
        s.screen = .list;
        s.confirm = null;
        s.confirm_fingerprint = null;
        s.selection = .{};
        s.top = 0;
        return .back;
    }
    const l = view.layout;
    s.selection = menu_selection.fit(s.selection, l.counts());
    keepVisible(s, l);
    return .none;
}

pub fn press(s: *State, view: View, key: Key) Effect {
    switch (s.screen) {
        .list => {
            const i = s.selectedIndex(view.rows) orelse return if (key == .escape) .close else .none;
            switch (key) {
                .up => s.select(view.rows[i -| 1].status.name),
                .down => s.select(view.rows[@min(i + 1, view.rows.len - 1)].status.name),
                .left, .right => {},
                .enter => {
                    const name = view.rows[i].status.name;
                    s.select(name);
                    s.screen = .server;
                    // Its tools load from now on, and the composer is empty.
                    s.selection = menu_selection.opened(serverLayout(view.rows[i], .loading, "", s.window).counts());
                    s.top = 0;
                    return .{ .open = name };
                },
                .escape => return .close,
            }
            return .none;
        },
        .server => {
            const r = view.open orelse return settle(s, view);
            const l = view.layout;
            // A key acts on what the panel draws: the selection it draws,
            // and the lines, which differ from `top` after the terminal
            // shrinks.
            s.selection = menu_selection.fit(s.selection, l.counts());
            if (key == .up or key == .down) keepVisible(s, l);
            switch (key) {
                .up => s.selection = menu_selection.up(s.selection, l.counts()),
                .down => s.selection = menu_selection.down(s.selection, l.counts()),
                .left, .right => {},
                .enter => {
                    var buf: [max_choices]Choice = undefined;
                    const cs = choices(r, &buf);
                    const chosen = switch (l.selected(s.selection) orelse return .none) {
                        .choice => |i| cs[i],
                        .tool => return .none,
                    };
                    if (!chosen.asks()) return .{ .run = .{ .choice = chosen, .server = r.status.name, .source = r.status.source } };
                    s.screen = .confirm;
                    s.confirm = chosen;
                    s.confirm_fingerprint = if (chosen == .approve) r.status.fingerprint else null;
                    s.answer_no = false;
                    return .none;
                },
                .escape => {
                    s.screen = .list;
                    s.selection = .{};
                    s.top = 0;
                    return .back;
                },
            }
            keepVisible(s, l);
            return .none;
        },
        // Only the answer moves while a confirmation is open: ← chooses yes
        // and → no, and Enter on no is Esc.
        .confirm => {
            const r = view.open orelse return settle(s, view);
            const c = s.confirm.?;
            switch (key) {
                .left => if (c.asksOnRow()) {
                    s.answer_no = false;
                },
                .right => if (c.asksOnRow()) {
                    s.answer_no = true;
                },
                .enter => if (c.asksOnRow() and s.answer_no) {
                    s.screen = .server;
                    s.confirm = null;
                    s.confirm_fingerprint = null;
                    s.answer_no = false;
                } else {
                    const fp = s.confirm_fingerprint;
                    // A removed server has no screen to come back to.
                    s.screen = if (c == .remove) .list else .server;
                    s.confirm = null;
                    s.confirm_fingerprint = null;
                    if (c == .remove) {
                        s.selection = .{};
                        s.top = 0;
                    }
                    return .{ .run = .{ .choice = c, .server = r.status.name, .source = r.status.source, .confirm_fingerprint = fp } };
                },
                .escape => {
                    s.screen = .server;
                    s.confirm = null;
                    s.confirm_fingerprint = null;
                    s.answer_no = false;
                },
                .up, .down => {},
            }
            return .none;
        },
    }
}

fn keepVisible(s: *State, l: Layout) void {
    s.top = l.scrollTop(s.top, s.selection, l.window);
}

/// How long news of a sign-in stays on the status line.
pub const news_ms: i64 = 5000;

/// The link a waiting sign-in offers when the browser didn't open, in the
/// transcript and on the server's screen alike.
pub const sign_in_link_label = "Open the sign-in page";

/// The most bytes of a waiting sign-in's address that fx draws as text, in
/// the transcript, on the server's screen, and in `fx mcp login` alike; a
/// longer one ends in
/// "...". The server sends the address, so this bounds what a frame draws.
pub const max_sign_in_text_bytes: usize = 16 * 1024;

/// The longest the status line waits for servers to finish starting.
pub const startup_quiet_ms: i64 = 10_000;

/// Whether servers started `since_start_ms` ago are done starting: none is
/// still connecting or retrying, or `startup_quiet_ms` passed. An idle server
/// waits until something needs it, so it holds nothing back. Until
/// then the count of servers that need the user would climb while they
/// report in, so the status line waits and shows the total once.
pub fn startupSettled(statuses: []const runtime.Status, since_start_ms: i64) bool {
    if (since_start_ms >= startup_quiet_ms) return true;
    for (statuses) |s| switch (s.state) {
        .connecting, .retrying => if (!needsAttention(s)) return false,
        else => {},
    };
    return true;
}

/// The servers the user already saw needing attention, by name, so the
/// status line can stop repeating them once they've sent a prompt.
pub const Seen = struct {
    pub const capacity = 128;
    hashes: [capacity]u64 = undefined,
    len: usize = 0,
    /// More servers needed attention than fit; every one counts as seen.
    overflowed: bool = false,

    /// Remembers every server in `statuses` that needs attention now, but a
    /// dropped login (`staysUntilFixed`).
    pub fn record(seen: *Seen, statuses: []const runtime.Status) void {
        seen.* = .{};
        for (statuses) |s| {
            if (!needsAttention(s) or staysUntilFixed(s)) continue;
            if (seen.len == capacity) {
                seen.overflowed = true;
                return;
            }
            seen.hashes[seen.len] = nameHash(s.name);
            seen.len += 1;
        }
    }

    fn contains(seen: *const Seen, name: []const u8) bool {
        if (seen.overflowed) return true;
        const h = nameHash(name);
        for (seen.hashes[0..seen.len]) |x| if (x == h) return true;
        return false;
    }

    fn nameHash(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }
};

/// The servers in `statuses` that need attention and aren't in `seen`,
/// copied into `out`: what the status line still has to say. A dropped login
/// is always in it (`staysUntilFixed`).
pub fn unseen(statuses: []const runtime.Status, seen: *const Seen, out: []runtime.Status) []runtime.Status {
    var n: usize = 0;
    for (statuses) |s| {
        if (n == out.len) break;
        if (!needsAttention(s)) continue;
        if (!staysUntilFixed(s) and seen.contains(s.name)) continue;
        out[n] = s;
        n += 1;
    }
    return out[0..n];
}

/// What the status line says about MCP, written into `buf`: fresh news,
/// else the sign-in waiting for the browser, else what needs the user until
/// it's handled. Empty when nothing does, a server that only connects
/// included: `/mcp` lists every server.
/// `notes` counts config problems, which `/mcp list` shows.
pub fn statusLine(buf: []u8, statuses: []const runtime.Status, signing_in: ?[]const u8, news: ?[]const u8, notes: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (news) |text| {
        writeSafe(&w, text);
        return whole(w.buffered());
    }
    if (signing_in) |name| {
        w.writeAll("Signing in to ") catch {};
        writeSafe(&w, name);
        w.writeAll(" · /mcp") catch {};
        return whole(w.buffered());
    }
    var needs: usize = 0;
    var first: ?runtime.Status = null;
    for (statuses) |s| {
        if (!needsAttention(s)) continue;
        if (needs == 0) first = s;
        needs += 1;
    }
    if (needs == 1) {
        // `w` writes into the fixed `buf`: a full buffer only cuts the line, and `whole` ends it at a whole character.
        writeSafe(&w, first.?.name);
        w.writeByte(' ') catch {};
        writeAttention(&w, first.?);
        w.writeAll(" · /mcp") catch {};
    } else if (needs > 1) {
        fmt_rt.print(&w, "{d} MCP need attention · /mcp", .{needs}) catch {};
    } else if (notes > 0) {
        fmt_rt.print(&w, "MCP config has {d} problem{s} · /mcp list", .{ notes, if (notes == 1) "" else "s" }) catch {};
    }
    return whole(w.buffered());
}

/// Whether a server waits on the user: the servers the status line counts,
/// and the list's "Needs attention" group. A disabled or rejected server
/// was the user's choice, so it doesn't.
pub fn needsAttention(s: runtime.Status) bool {
    return status_words.attention(s) != null;
}

/// A login fx held that dropped, renewal or saved login refused: the status
/// line keeps saying so after a prompt, until a login, a logout, or a
/// remove ends it, or the server no longer asks for one. Other attention
/// items are seen once the user sends a prompt.
fn staysUntilFixed(s: runtime.Status) bool {
    return s.needs_login and s.reason.kind.dropped();
}

/// What a server needs from the user, in `status_words`' words. The variable a
/// server names comes from config, so it is written safe like a name.
fn writeAttention(w: *std.Io.Writer, s: runtime.Status) void {
    var buf: [max_attention_bytes]u8 = undefined;
    var words: std.Io.Writer = .fixed(&buf);
    // A name longer than `buf` only cuts the words; `whole` ends them at a whole character.
    words.print("{f}", .{status_words.attention(s).?}) catch {};
    writeSafe(w, whole(words.buffered()));
}

/// Room for the longest attention words with a variable's name; a longer name is cut at a whole character.
const max_attention_bytes = 160;

/// Names and reasons come from config and servers: control characters,
/// C1 included, become `?`.
fn writeSafe(w: *std.Io.Writer, text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const c1 = c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f;
        if (c < 0x20 or c == 0x7f or c1) {
            w.writeByte('?') catch return;
            if (c1) i += 1;
        } else w.writeByte(c) catch return;
    }
}

/// A full buffer may end inside a character; drop the partial one.
fn whole(bytes: []const u8) []const u8 {
    var end = bytes.len;
    while (end > 0 and !std.unicode.utf8ValidateSlice(bytes[0..end])) end -= 1;
    return bytes[0..end];
}

const testing = std.testing;

test "the status line puts news first, then what needs the user, and is quiet when nothing does" {
    var buf: [96]u8 = undefined;
    const plain: runtime.Status = .{ .name = "plain", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    const ready: runtime.Status = .{ .name = "linear", .source = .profile, .transport = .http, .state = .ready };
    const off: runtime.Status = .{ .name = "old", .source = .profile, .transport = .stdio, .state = .disabled };
    const proj: runtime.Status = .{ .name = "proj", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval };
    try testing.expectEqualStrings("Signed in to plain", statusLine(&buf, &.{ plain, ready }, null, "Signed in to plain", 0));
    try testing.expectEqualStrings("Signing in to plain · /mcp", statusLine(&buf, &.{ plain, ready }, "plain", null, 0));
    try testing.expectEqualStrings("plain needs login · /mcp", statusLine(&buf, &.{ plain, ready, off }, null, null, 0));
    try testing.expectEqualStrings("2 MCP need attention · /mcp", statusLine(&buf, &.{ plain, proj, ready }, null, null, 3));
    // One server says its row words (`status_words`), why it needs a login included.
    try testing.expectEqualStrings("proj waiting for approval · /mcp", statusLine(&buf, &.{ proj, ready }, null, null, 0));
    const keyed: runtime.Status = .{ .name = "keyed", .source = .profile, .transport = .http, .state = .missing_env, .missing = "TOKEN\x1b" };
    try testing.expectEqualStrings("keyed needs $TOKEN? · /mcp", statusLine(&buf, &.{keyed}, null, null, 0));
    var refused = plain;
    refused.reason = .{ .kind = .login_refused, .code = "invalid_token" };
    try testing.expectEqualStrings("plain needs login · login refused · /mcp", statusLine(&buf, &.{refused}, null, null, 0));
    refused.reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 };
    try testing.expectEqualStrings("plain needs login · renewal refused · /mcp", statusLine(&buf, &.{refused}, null, null, 0));
    try testing.expectEqualStrings("MCP config has 2 problems · /mcp list", statusLine(&buf, &.{ready}, null, null, 2));
    // All is well, starting included: nothing to say.
    const starting: runtime.Status = .{ .name = "web", .source = .profile, .transport = .http, .state = .connecting };
    try testing.expectEqualStrings("", statusLine(&buf, &.{ ready, off, starting }, null, null, 0));
    try testing.expectEqualStrings("", statusLine(&buf, &.{}, null, null, 0));
}

test "the status line says which server keeps failing, and nothing about servers that only connect" {
    var buf: [96]u8 = undefined;
    const ready: runtime.Status = .{ .name = "linear", .source = .profile, .transport = .http, .state = .ready };
    const plain: runtime.Status = .{ .name = "plain", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    const starting: runtime.Status = .{ .name = "web", .source = .profile, .transport = .http, .state = .connecting };
    try testing.expectEqualStrings("", statusLine(&buf, &.{ starting, ready }, null, null, 0));
    try testing.expectEqualStrings("", statusLine(&buf, &.{starting}, null, null, 0));

    // A server that retries and never got ready since fx loaded its config needs the user.
    const broken: runtime.Status = .{ .name = "broken", .source = .profile, .transport = .stdio, .state = .retrying, .keeps_failing = true };
    try testing.expectEqualStrings("broken keeps failing · /mcp", statusLine(&buf, &.{ broken, starting, ready }, null, null, 0));
    try testing.expectEqualStrings("2 MCP need attention · /mcp", statusLine(&buf, &.{ broken, plain }, null, null, 0));
    // One that was ready and went down only reconnects.
    var reconnecting = broken;
    reconnecting.keeps_failing = false;
    try testing.expectEqualStrings("", statusLine(&buf, &.{ reconnecting, ready }, null, null, 0));
}

test "the status line waits for servers to finish starting, at most startup_quiet_ms" {
    const ready: runtime.Status = .{ .name = "a", .source = .profile, .transport = .http, .state = .ready };
    const login: runtime.Status = .{ .name = "b", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    const connecting: runtime.Status = .{ .name = "c", .source = .profile, .transport = .http, .state = .connecting };
    const waits_for_need: runtime.Status = .{ .name = "d", .source = .profile, .transport = .stdio, .state = .idle };
    // A server still starting holds the line back.
    try testing.expect(!startupSettled(&.{ ready, login, connecting }, 100));
    // One that waits until something needs it does not.
    try testing.expect(startupSettled(&.{ ready, waits_for_need }, 100));
    // Waiting on a login is an answer, not a server still starting.
    try testing.expect(startupSettled(&.{ ready, login }, 100));
    // A slow server doesn't hold it back for long.
    try testing.expect(startupSettled(&.{connecting}, startup_quiet_ms));
}

test "after a prompt, the status line names only servers that newly need attention" {
    const login: runtime.Status = .{ .name = "linear", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    const ready: runtime.Status = .{ .name = "notion", .source = .profile, .transport = .http, .state = .ready };
    var seen: Seen = .{};
    seen.record(&.{ login, ready });
    var out: [4]runtime.Status = undefined;
    // What the user already saw isn't repeated.
    try testing.expectEqual(@as(usize, 0), unseen(&.{ login, ready }, &seen, &out).len);
    // A server that newly needs attention is.
    var broken = ready;
    broken.state = .failed;
    const fresh = unseen(&.{ login, broken }, &seen, &out);
    try testing.expectEqual(@as(usize, 1), fresh.len);
    try testing.expectEqualStrings("notion", fresh[0].name);
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("notion failed · /mcp", statusLine(&buf, fresh, null, null, 0));
}

test "a dropped login stays on the status line after a prompt, until it is fixed" {
    var dropped: runtime.Status = .{ .name = "datadog", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    dropped.reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 };
    var refused = dropped;
    refused.name = "linear";
    refused.reason = .{ .kind = .login_refused, .code = "invalid_token" };
    const never: runtime.Status = .{ .name = "plain", .source = .profile, .transport = .http, .state = .idle, .needs_login = true };
    var more = never;
    more.name = "scoped";
    more.reason = .{ .kind = .more_scopes };
    const proj: runtime.Status = .{ .name = "proj", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval };
    var seen: Seen = .{};
    seen.record(&.{ dropped, refused, never, more, proj });
    var out: [8]runtime.Status = undefined;
    // A dropped login, refused renewal or refused login, isn't seen by a prompt; the rest are.
    const left = unseen(&.{ dropped, refused, never, more, proj }, &seen, &out);
    try testing.expectEqual(@as(usize, 2), left.len);
    try testing.expectEqualStrings("datadog", left[0].name);
    try testing.expectEqualStrings("linear", left[1].name);
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("datadog needs login · renewal refused · /mcp", statusLine(&buf, left[0..1], null, null, 0));
    // Logged in again, it leaves the line; dropped again later, it's back.
    const fixed: runtime.Status = .{ .name = "datadog", .source = .profile, .transport = .http, .state = .ready };
    try testing.expectEqual(@as(usize, 1), unseen(&.{ fixed, refused }, &seen, &out).len);
    try testing.expectEqual(@as(usize, 2), unseen(&.{ dropped, refused }, &seen, &out).len);
    // More servers than `Seen` holds still leave a dropped login on the line.
    const full: Seen = .{ .overflowed = true };
    try testing.expectEqual(@as(usize, 1), unseen(&.{ never, refused }, &full, &out).len);
}

test "the status line keeps names inert and never ends inside a character" {
    var buf: [96]u8 = undefined;
    const evil: runtime.Status = .{ .name = "a\x1b[31mb\xc2\x9b", .source = .profile, .transport = .http, .state = .failed };
    try testing.expectEqualStrings("a?[31mb? failed · /mcp", statusLine(&buf, &.{evil}, null, null, 0));
    var small: [8]u8 = undefined;
    try testing.expectEqualStrings("Signed ", statusLine(&small, &.{}, null, "Signed \u{00e9}", 0));
}

fn testRow(name: []const u8, state: runtime.State, extra: struct {
    source: @FieldType(runtime.Status, "source") = .profile,
    transport: @FieldType(runtime.Status, "transport") = .http,
    needs_login: bool = false,
    signed_in: bool = false,
}) Row {
    return .{ .status = .{
        .name = name,
        .source = extra.source,
        .transport = extra.transport,
        .state = state,
        .needs_login = extra.needs_login,
        .signed_in = extra.signed_in,
    } };
}

fn choiceList(r: Row, buf: *[max_choices]Choice) []const Choice {
    return choices(r, buf);
}

test "a server's choices start with its next step and end with Remove" {
    var b: [max_choices]Choice = undefined;
    try testing.expectEqualSlices(Choice, &.{ .login, .remove }, choiceList(testRow("a", .failed, .{ .needs_login = true }), &b));
    try testing.expectEqualSlices(Choice, &.{ .logout, .remove }, choiceList(testRow("a", .ready, .{ .signed_in = true }), &b));
    try testing.expectEqualSlices(Choice, &.{.remove}, choiceList(testRow("a", .ready, .{}), &b));
    try testing.expectEqualSlices(Choice, &.{ .approve, .reject, .remove }, choiceList(testRow("a", .waiting_for_approval, .{ .source = .workspace }), &b));
    try testing.expectEqualSlices(Choice, &.{ .approve, .remove }, choiceList(testRow("a", .rejected, .{ .source = .workspace }), &b));
    try testing.expectEqualSlices(Choice, &.{ .reject, .remove }, choiceList(testRow("a", .idle, .{ .source = .workspace, .transport = .stdio }), &b));
    try testing.expectEqualSlices(Choice, &.{ .login, .logout, .reject, .remove }, choiceList(testRow("a", .retrying, .{ .source = .workspace, .needs_login = true, .signed_in = true }), &b));
    try testing.expect(Choice.remove.asks() and Choice.approve.asks() and Choice.reject.asks());
    try testing.expect(!Choice.login.asks() and !Choice.logout.asks());
}

test "the filter matches server names and tools as every menu does" {
    const tools = [_]Tool{
        .{ .name = "create_issue", .description = "Open a ticket" },
        .{ .name = "close_issue", .description = "Close a ticket that is open" },
    };
    try testing.expectEqual(@as(usize, 1), toolCount(.{ .ready = &tools }, "createissue"));
    try testing.expectEqual(@as(usize, 2), toolCount(.{ .ready = &tools }, "ticket open"));
    try testing.expectEqual(@as(usize, 0), toolCount(.{ .ready = &tools }, "tkt"));
    // `open a` is in the first description as typed, and in the second only
    // word by word, so only the first is kept.
    try testing.expectEqual(@as(usize, 1), toolCount(.{ .ready = &tools }, "open a"));
    try testing.expectEqualStrings("create_issue", nthTool(&tools, "open a", 0).?.name);
    try testing.expect(nthTool(&tools, "open a", 1) == null);

    const rows = [_]Row{ testRow("context7", .ready, .{}), testRow("linear", .ready, .{}) };
    var buf: [2]Row = undefined;
    var s: State = .{ .active = true };
    try testing.expectEqual(@as(usize, 1), viewOf(&s, &rows, "LIN", .loading, &buf).rows.len);
    try testing.expectEqual(@as(usize, 2), viewOf(&s, &rows, "", .loading, &buf).rows.len);
    // `li` is not in `context7`, only at the start of `linear`.
    try testing.expectEqual(@as(usize, 1), viewOf(&s, &rows, "li", .loading, &buf).rows.len);
    try testing.expectEqualStrings("linear", viewOf(&s, &rows, "li", .loading, &buf).rows[0].status.name);
    try testing.expectEqualStrings("context7", viewOf(&s, &rows, "ctx7", .loading, &buf).rows[0].status.name);
    // The open server is found among all servers, whatever the filter.
    s.select("context7");
    s.screen = .server;
    try testing.expectEqualStrings("context7", viewOf(&s, &rows, "lin", .loading, &buf).open.?.status.name);
}

test "the list shows the servers that need attention first, then the ones that work, each by name" {
    const rows = [_]Row{
        testRow("linear", .failed, .{ .needs_login = true }),
        testRow("context7", .ready, .{}),
        testRow("proj", .waiting_for_approval, .{ .source = .workspace }),
        testRow("old", .disabled, .{ .needs_login = true }),
        testRow("docs", .idle, .{}),
    };
    var buf: [5]Row = undefined;
    var s: State = .{};
    open(&s);
    const v = viewOf(&s, &rows, "", .loading, &buf);
    var names: [5][]const u8 = undefined;
    for (v.rows, 0..) |r, i| names[i] = r.status.name;
    try testing.expectEqualSlices([]const u8, &.{ "linear", "proj", "context7", "docs", "old" }, names[0..v.rows.len]);
    try testing.expectEqual(@as(usize, 2), v.attention_len);
    // Case doesn't change a server's place.
    try testing.expect(byName({}, testRow("aws", .ready, .{}), testRow("GitLab", .ready, .{})));
    try testing.expect(byName({}, testRow("GitLab", .ready, .{}), testRow("notion", .ready, .{})));
    // ↓ follows the groups, from the last server that needs attention into the first that works.
    s.select("proj");
    _ = press(&s, v, .down);
    try testing.expectEqualStrings("context7", s.selectedName());
    // A filter that keeps no server needing attention has no such group.
    try testing.expectEqual(@as(usize, 0), viewOf(&s, &rows, "doc", .loading, &buf).attention_len);
}

test "the list sorts thousands of servers by name in n log n comparisons" {
    // In config order s4999 down to s0000, the worst order for an insertion sort.
    const count: usize = 5000;
    const rows = try testing.allocator.alloc(Row, count);
    defer testing.allocator.free(rows);
    const names = try testing.allocator.alloc([5]u8, count);
    defer testing.allocator.free(names);
    for (rows, names, 0..) |*r, *n, i| r.* = testRow(try std.mem.print(n, "s{d:0>4}", .{count - 1 - i}), .ready, .{});
    const buf = try testing.allocator.alloc(Row, count);
    defer testing.allocator.free(buf);
    var s: State = .{};
    open(&s);
    test_name_compares = 0;
    const v = viewOf(&s, rows, "", .loading, buf);
    const compares = test_name_compares;
    try testing.expectEqual(count, v.rows.len);
    for (v.rows[0 .. count - 1], v.rows[1..]) |a, b| try testing.expect(byName({}, a, b));
    try testing.expect(compares <= 2 * count * std.math.log2_int_ceil(usize, count));
}

test "the list opens on the first server that needs attention, and Enter, Enter logs it in" {
    const rows = [_]Row{
        testRow("aws", .ready, .{}),
        testRow("linear", .idle, .{ .needs_login = true }),
        testRow("notion", .ready, .{}),
    };
    var buf: [3]Row = undefined;
    var s: State = .{};
    open(&s);
    const v = viewOf(&s, &rows, "", .loading, &buf);
    try testing.expectEqualStrings("linear", v.rows[s.selectedIndex(v.rows).?].status.name);
    const opened = press(&s, v, .enter);
    try testing.expectEqualStrings("linear", opened.open);
    const on_server = viewOf(&s, &rows, "", .needs_login, &buf);
    const run = press(&s, on_server, .enter);
    try testing.expectEqual(Choice.login, run.run.choice);
    try testing.expectEqualStrings("linear", run.run.server);
    // With none needing attention, the list opens on its first row, as a typed filter does.
    open(&s);
    const working = viewOf(&s, &.{ rows[0], rows[2] }, "", .loading, &buf);
    try testing.expectEqualStrings("aws", working.rows[s.selectedIndex(working.rows).?].status.name);
    const filtered = viewOf(&s, &rows, "o", .loading, &buf);
    try testing.expectEqualStrings("notion", filtered.rows[s.selectedIndex(filtered.rows).?].status.name);
}

test "the list keeps its selection by name, and Enter opens the server" {
    const rows = [_]Row{ testRow("context7", .ready, .{}), testRow("linear", .failed, .{ .needs_login = true }), testRow("docs", .idle, .{}) };
    var s: State = .{};
    open(&s);
    try testing.expectEqual(Effect.none, press(&s, .{ .rows = &rows }, .down));
    try testing.expectEqualStrings("linear", s.selectedName());
    _ = press(&s, .{ .rows = &rows }, .down);
    _ = press(&s, .{ .rows = &rows }, .down);
    try testing.expectEqualStrings("docs", s.selectedName());
    // A reload that drops a server above doesn't move the selection.
    const fewer = [_]Row{ rows[1], rows[2] };
    try testing.expectEqual(@as(?usize, 1), s.selectedIndex(&fewer));
    // A filter that hides the selection falls back to the first match.
    const filtered = [_]Row{rows[0]};
    try testing.expectEqual(@as(?usize, 0), s.selectedIndex(&filtered));
    const effect = press(&s, .{ .rows = &filtered }, .enter);
    try testing.expectEqualStrings("context7", effect.open);
    try testing.expectEqual(Screen.server, s.screen);
    var empty: State = .{ .active = true };
    try testing.expectEqual(Effect.close, press(&empty, .{ .rows = &.{} }, .escape));
}

test "on a server, the next step is selected, and asking actions confirm first" {
    const r = testRow("linear", .failed, .{ .needs_login = true });
    var s: State = .{ .active = true, .screen = .server };
    const view: View = .{ .rows = &.{}, .open = r, .layout = serverLayout(r, .needs_login, "", 9) };
    const run = press(&s, view, .enter);
    try testing.expectEqual(Choice.login, run.run.choice);
    try testing.expectEqualStrings("linear", run.run.server);

    _ = press(&s, view, .down);
    try testing.expectEqual(Effect.none, press(&s, view, .enter));
    try testing.expectEqual(Screen.confirm, s.screen);
    // Nothing moves while the confirmation is open, and Esc cancels it.
    _ = press(&s, view, .up);
    try testing.expectEqual(Selection{ .index = 1 }, s.selection);
    _ = press(&s, view, .escape);
    try testing.expectEqual(Screen.server, s.screen);
    _ = press(&s, view, .enter);
    const removed = press(&s, view, .enter);
    try testing.expectEqual(Choice.remove, removed.run.choice);
    // Confirmed, Remove goes straight back to the list.
    try testing.expectEqual(Screen.list, s.screen);
    try testing.expectEqual(Selection{}, s.selection);
    try testing.expectEqual(Effect.close, press(&s, view, .escape));
}

test "a question on its row chooses yes or no with left and right" {
    const r = testRow("linear", .failed, .{ .needs_login = true });
    var s: State = .{ .active = true, .screen = .server, .selection = .{ .index = 1 } };
    const view: View = .{ .rows = &.{}, .open = r, .layout = serverLayout(r, .needs_login, "", 9) };
    _ = press(&s, view, .enter);
    try testing.expectEqual(Screen.confirm, s.screen);
    try testing.expect(!s.answer_no);
    // → chooses no, and Enter on no runs nothing and goes back.
    _ = press(&s, view, .right);
    try testing.expect(s.answer_no);
    try testing.expectEqual(Effect.none, press(&s, view, .enter));
    try testing.expectEqual(Screen.server, s.screen);
    try testing.expect(!s.answer_no);
    // Asked again, it starts on yes; ← keeps yes, and Enter removes.
    _ = press(&s, view, .enter);
    _ = press(&s, view, .right);
    _ = press(&s, view, .left);
    try testing.expectEqual(Choice.remove, press(&s, view, .enter).run.choice);

    // An approval keeps its own screen, where ← and → choose nothing.
    const proj = testRow("proj", .waiting_for_approval, .{ .source = .workspace });
    var a: State = .{ .active = true, .screen = .confirm, .confirm = .approve };
    const approval: View = .{ .rows = &.{}, .open = proj, .layout = serverLayout(proj, .needs_approval, "", 9) };
    _ = press(&a, approval, .right);
    try testing.expect(!a.answer_no);
    try testing.expectEqual(Choice.approve, press(&a, approval, .enter).run.choice);
}

test "Remove runs on the file its server comes from, so a name in both files still goes" {
    // `/mcp remove NAME` alone refuses a name that both files define.
    const cases = [_]struct { row: Row, words: []const []const u8 }{
        .{ .row = testRow("dup", .ready, .{}), .words = &.{ "remove", "--global", "dup" } },
        .{ .row = testRow("dup", .ready, .{ .source = .workspace }), .words = &.{ "remove", "--project", "dup" } },
        .{ .row = testRow("dup", .ready, .{ .source = .acp }), .words = &.{ "remove", "dup" } },
    };
    for (cases) |case| {
        var s: State = .{ .active = true, .screen = .confirm, .confirm = .remove };
        const view: View = .{ .rows = &.{}, .open = case.row, .layout = serverLayout(case.row, .loading, "", 9) };
        const run = press(&s, view, .enter).run;
        try testing.expectEqual(Choice.remove, run.choice);
        try testing.expectEqualStrings("dup", run.server);
        try testing.expectEqual(case.row.status.source, run.source);
        const hint = commandOf(.remove, case.row);
        const words = hint.words();
        try testing.expectEqual(case.words.len, words.len);
        for (case.words, words) |want, got| try testing.expectEqualStrings(want, got);
    }
    // Every other choice emits its typed run on the name alone and keeps its display hint.
    const r = testRow("linear", .failed, .{ .needs_login = true });
    var s: State = .{ .active = true, .screen = .server };
    const run = press(&s, .{ .rows = &.{}, .open = r, .layout = serverLayout(r, .needs_login, "", 9) }, .enter).run;
    try testing.expectEqual(Choice.login, run.choice);
    try testing.expectEqualStrings("linear", run.server);
    try testing.expectEqual(r.status.source, run.source);
    const hint = commandOf(.login, r);
    const words = hint.words();
    try testing.expectEqual(@as(usize, 2), words.len);
    try testing.expectEqualStrings("login", words[0]);
    try testing.expectEqualStrings("linear", words[1]);
}

test "menu Run emits typed server identity for leading-dash names across all five choices" {
    const names = [_][]const u8{ "--all", "-h", "--help", "--no-browser", "--global", "--project", "--json" };
    const Source = @FieldType(runtime.Status, "source");
    for (names) |name| {
        const immediate = [_]struct { choice: Choice, row: Row }{
            .{ .choice = .login, .row = testRow(name, .failed, .{ .source = .profile, .needs_login = true }) },
            .{ .choice = .logout, .row = testRow(name, .ready, .{ .source = .workspace, .signed_in = true }) },
        };
        for (immediate) |case| {
            var s: State = .{ .active = true, .screen = .server };
            const view: View = .{ .rows = &.{}, .open = case.row, .layout = serverLayout(case.row, .loading, "", 9) };
            const run = press(&s, view, .enter).run;
            try testing.expectEqual(case.choice, run.choice);
            try testing.expectEqualStrings(name, run.server);
            try testing.expectEqual(case.row.status.source, run.source);
        }
        const confirmed = [_]struct { choice: Choice, source: Source }{
            .{ .choice = .approve, .source = .workspace },
            .{ .choice = .reject, .source = .workspace },
            .{ .choice = .remove, .source = .profile },
            .{ .choice = .remove, .source = .workspace },
            .{ .choice = .remove, .source = .acp },
        };
        for (confirmed) |case| {
            const row = testRow(name, .waiting_for_approval, .{ .source = case.source });
            var s: State = .{ .active = true, .screen = .confirm, .confirm = case.choice };
            const view: View = .{ .rows = &.{}, .open = row, .layout = serverLayout(row, .loading, "", 9) };
            const run = press(&s, view, .enter).run;
            try testing.expectEqual(case.choice, run.choice);
            try testing.expectEqualStrings(name, run.server);
            try testing.expectEqual(case.source, run.source);
        }
    }
}

test "the selection moves on from the choices through the tools, and the screen scrolls" {
    var tools: [30]Tool = undefined;
    for (&tools) |*t| t.* = .{ .name = "t", .description = "" };
    const r = testRow("github", .ready, .{ .signed_in = true });
    const layout = serverLayout(r, .{ .ready = &tools }, "", 8);
    // http, file, status, and a blank.
    try testing.expectEqual(@as(usize, 4), layout.lead);
    try testing.expectEqual(@as(usize, 2), layout.choices);
    try testing.expectEqual(@as(usize, 38), layout.lines());
    var s: State = .{ .active = true, .screen = .server };
    const view: View = .{ .rows = &.{}, .open = r, .layout = layout };
    for (0..10) |_| _ = press(&s, view, .down);
    try testing.expectEqual(@as(usize, 10), layout.position(s.selection));
    // The selected tool is in view, above the count of what's below.
    const at = layout.line(layout.position(s.selection));
    try testing.expect(at >= s.top and at < s.top + layout.shownIn(layout.window));
    // Enter on a tool does nothing.
    try testing.expectEqual(Effect.none, press(&s, view, .enter));
    for (0..40) |_| _ = press(&s, view, .down);
    try testing.expectEqual(@as(usize, 31), layout.position(s.selection));
    try testing.expectEqual(layout.lines() - layout.shownIn(layout.window), s.top);
    for (0..40) |_| _ = press(&s, view, .up);
    try testing.expectEqual(@as(usize, 0), s.top);
}

test "a move on a short panel starts from the lines it draws" {
    var tools: [30]Tool = undefined;
    for (&tools) |*t| t.* = .{ .name = "t", .description = "" };
    const rows = [_]Row{testRow("github", .ready, .{ .signed_in = true })};
    var s: State = .{ .active = true, .screen = .server };
    s.select("github");
    const all: Tools = .{ .ready = &tools };
    // On the full panel the fifth item is on line 10, and line 0 is on top.
    for (0..4) |_| _ = press(&s, viewOf(&s, &rows, "", all, &.{}), .down);
    const full = viewOf(&s, &rows, "", all, &.{}).layout;
    try testing.expectEqual(@as(usize, 10), full.line(full.position(s.selection)));
    try testing.expectEqual(@as(usize, 0), s.top);
    // A short terminal draws 6 lines: lines 6 to 10, then the count below.
    s.window = 6;
    // ↑ selects line 9, which is drawn already, so the lines stay.
    _ = press(&s, viewOf(&s, &rows, "", all, &.{}), .up);
    try testing.expectEqual(@as(usize, 3), full.position(s.selection));
    try testing.expectEqual(@as(usize, 6), s.top);
    _ = settle(&s, viewOf(&s, &rows, "", all, &.{}));
    try testing.expectEqual(@as(usize, 6), s.top);
    _ = press(&s, viewOf(&s, &rows, "", all, &.{}), .down);
    try testing.expectEqual(@as(usize, 6), s.top);

    // Four tools fill the full panel's 12 lines; on 6 lines, the last tool
    // keeps lines 7 to 11 on screen through a refresh and a move.
    const few: Tools = .{ .ready = tools[0..4] };
    var f: State = .{ .active = true, .screen = .server, .window = 6 };
    f.select("github");
    for (0..5) |_| _ = press(&f, viewOf(&f, &rows, "", few, &.{}), .down);
    try testing.expectEqual(@as(usize, 7), f.top);
    _ = settle(&f, viewOf(&f, &rows, "", few, &.{}));
    try testing.expectEqual(@as(usize, 7), f.top);
    _ = press(&f, viewOf(&f, &rows, "", few, &.{}), .up);
    try testing.expectEqual(@as(usize, 7), f.top);
}

test "on a short panel, Up onto the first choice keeps it in view" {
    var tools: [3]Tool = undefined;
    for (&tools) |*t| t.* = .{ .name = "t", .description = "" };
    const r = testRow("github", .ready, .{});
    for (1..6) |window| {
        const l = serverLayout(r, .{ .ready = &tools }, "", window);
        var s: State = .{ .active = true, .screen = .server, .window = window };
        const view: View = .{ .rows = &.{}, .open = r, .layout = l };
        _ = press(&s, view, .down);
        _ = press(&s, view, .up);
        try testing.expectEqual(@as(usize, 0), l.position(s.selection));
        try testing.expect(l.lead >= s.top and l.lead < s.top + l.shownIn(l.window));
    }
    // Where the first choice fits below the facts, the facts show too.
    const tall = serverLayout(r, .{ .ready = &tools }, "", 6);
    var s: State = .{ .active = true, .screen = .server, .window = 6 };
    _ = press(&s, .{ .rows = &.{}, .open = r, .layout = tall }, .down);
    _ = press(&s, .{ .rows = &.{}, .open = r, .layout = tall }, .up);
    try testing.expectEqual(@as(usize, 0), s.top);
}

test "typing on a server's screen narrows its tools; the list keeps its own filter" {
    const tools = [_]Tool{
        .{ .name = "search_logs", .description = "Find log lines" },
        .{ .name = "_dd_gff", .description = "Get feature flags" },
        .{ .name = "list_monitors", .description = "Monitors and their state" },
    };
    const r = testRow("datadog", .ready, .{ .signed_in = true });
    try testing.expectEqual(@as(usize, 3), toolCount(.{ .ready = &tools }, ""));
    // By name or by description, in any case.
    try testing.expectEqual(@as(usize, 3), toolCount(.{ .ready = &tools }, "_"));
    try testing.expectEqual(@as(usize, 1), toolCount(.{ .ready = &tools }, "FIND"));
    try testing.expectEqualStrings("_dd_gff", nthTool(&tools, "flag", 0).?.name);
    try testing.expectEqual(@as(?Tool, null), nthTool(&tools, "flag", 1));
    try testing.expectEqual(@as(usize, 0), toolCount(.loading, ""));

    // A filter selects the first tool it keeps, past the choices, and
    // nothing while it keeps none; none typed goes back to the first choice.
    var s: State = .{ .active = true, .screen = .server, .selection = .{ .index = 1 } };
    var layout = serverLayout(r, .{ .ready = &tools }, "monitor", 8);
    try testing.expectEqual(@as(usize, 1), layout.tools);
    filterChanged(&s, .{ .rows = &.{}, .open = r, .layout = layout });
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), layout.selected(s.selection));
    layout = serverLayout(r, .{ .ready = &tools }, "nothing", 8);
    filterChanged(&s, .{ .rows = &.{}, .open = r, .layout = layout });
    try testing.expectEqual(@as(?Item, null), layout.selected(s.selection));
    layout = serverLayout(r, .{ .ready = &tools }, "", 8);
    filterChanged(&s, .{ .rows = &.{}, .open = r, .layout = layout });
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), layout.selected(s.selection));

    var list: State = .{ .active = true };
    list.keepListFilter("dat");
    try testing.expectEqualStrings("dat", list.listFilter());
    // Never cut inside a character.
    const long = text_utils.repeat("a", name_capacity - 1) ++ "é";
    list.keepListFilter(long);
    try testing.expectEqual(@as(usize, name_capacity - 1), list.listFilter().len);
    // Off a server's screen a filter changes nothing.
    filterChanged(&list, .{ .rows = &.{} });
    try testing.expectEqual(Selection{}, list.selection);
}

test "a tool filter never leaves a choice selected for Enter: no match, tools that load late, or a login that adds a choice" {
    const tools = [_]Tool{
        .{ .name = "echo", .description = "Echo text" },
        .{ .name = "export_csv", .description = "Export as CSV" },
    };
    // Remove is the server's only choice.
    var r = testRow("fixture", .ready, .{});
    var rows = [_]Row{r};
    var s: State = .{ .active = true };
    var list_buf: [1]Row = undefined;
    _ = press(&s, viewOf(&s, &rows, "", .loading, &list_buf), .enter);
    try testing.expectEqual(Screen.server, s.screen);
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), viewOf(&s, &rows, "", .loading, &.{}).layout.selected(s.selection));

    // A filter that keeps no tool selects nothing, and Enter stays in search.
    filterChanged(&s, viewOf(&s, &rows, "zzz", .{ .ready = &tools }, &.{}));
    _ = settle(&s, viewOf(&s, &rows, "zzz", .{ .ready = &tools }, &.{}));
    try testing.expectEqual(@as(?Item, null), viewOf(&s, &rows, "zzz", .{ .ready = &tools }, &.{}).layout.selected(s.selection));
    try testing.expectEqual(Effect.none, press(&s, viewOf(&s, &rows, "zzz", .{ .ready = &tools }, &.{}), .enter));
    try testing.expectEqual(Screen.server, s.screen);

    // A filter typed while the tools load selects nothing until they come,
    // then the first tool it keeps.
    filterChanged(&s, viewOf(&s, &rows, "exp", .loading, &.{}));
    _ = settle(&s, viewOf(&s, &rows, "exp", .loading, &.{}));
    try testing.expectEqual(Effect.none, press(&s, viewOf(&s, &rows, "exp", .loading, &.{}), .enter));
    _ = settle(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}));
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}).layout.selected(s.selection));
    try testing.expectEqual(Effect.none, press(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}), .enter));
    try testing.expectEqual(Screen.server, s.screen);

    // A login adds Log out above Remove: the selected tool stays selected.
    r.status.signed_in = true;
    rows[0] = r;
    _ = settle(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}));
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}).layout.selected(s.selection));
    try testing.expectEqual(Effect.none, press(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}), .enter));

    // Up is the person choosing: it reaches Remove, and Enter asks.
    _ = press(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}), .up);
    try testing.expectEqual(Effect.none, press(&s, viewOf(&s, &rows, "exp", .{ .ready = &tools }, &.{}), .enter));
    try testing.expectEqual(Screen.confirm, s.screen);
    try testing.expectEqual(Choice.remove, s.confirm.?);
}

test "a server that goes away takes its screen back to the list" {
    var s: State = .{ .active = true, .screen = .confirm, .confirm = .remove, .selection = .{ .index = 1 } };
    try testing.expectEqual(Effect.back, settle(&s, .{ .rows = &.{} }));
    try testing.expectEqual(Screen.list, s.screen);
    try testing.expect(s.confirm == null);
    // Fewer choices after a login keep the selection on one that's left.
    const r = testRow("linear", .ready, .{});
    s = .{ .active = true, .screen = .server, .selection = .{ .index = 3 } };
    _ = settle(&s, .{ .rows = &.{}, .open = r, .layout = serverLayout(r, .loading, "", 9) });
    try testing.expectEqual(Selection{}, s.selection);
}

test "approve confirm freezes fingerprint across settle and clears on cancel or vanish" {
    const h1: [64]u8 = @splat('1');
    const h2: [64]u8 = @splat('2');
    var r = testRow("docs", .waiting_for_approval, .{ .source = .workspace, .transport = .stdio });
    r.status.fingerprint = h1;
    var s: State = .{};
    open(&s);
    _ = press(&s, .{ .rows = &.{r} }, .enter);
    _ = press(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) }, .enter);
    try testing.expectEqual(@as(?[64]u8, h1), s.confirm_fingerprint);
    r.status.fingerprint = h2;
    _ = settle(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) });
    try testing.expectEqual(@as(?[64]u8, h1), s.confirm_fingerprint);
    try testing.expectEqual(Effect{ .run = .{ .choice = .approve, .server = "docs", .source = .workspace, .confirm_fingerprint = h1 } }, press(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) }, .enter));
    try testing.expect(s.confirm_fingerprint == null);
    _ = press(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) }, .enter);
    _ = press(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) }, .escape);
    try testing.expect(s.confirm_fingerprint == null);
    _ = press(&s, .{ .rows = &.{r}, .open = r, .layout = serverLayout(r, .loading, "", 9) }, .enter);
    try testing.expectEqual(Effect.back, settle(&s, .{ .rows = &.{} }));
    try testing.expect(s.confirm_fingerprint == null);
}
