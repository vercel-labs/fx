//! Carries out one `plan.Step` for the Rex resume rule: the edits to Rex's
//! init.lua and fx.lua, fx's own state file, and every call to Rex. Rex is
//! reached only through `Rex`, so tests run with a fake and no process.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const plan = @import("plan.zig");
const records = @import("records.zig");

pub const Outcome = enum {
    none,
    added,
    verified,
    removed,
    skipped,
    rolled_back,
    /// The person has to add the rule: fx cannot write init.lua.
    blocked_read_only,
    /// The person has to add the rule: a link leads to no file that fx edits.
    blocked_link,
};

/// Talks to Rex. Block 2b gives the real one (it runs the `rex` command); tests pass a fake.
pub const Rex = struct {
    ctx: *anyopaque,
    /// Rex's records answer for this terminal, written into `out`, or null on any failure.
    records: *const fn (ctx: *anyopaque, out: []u8) ?[]const u8,
    /// True when `rex config check <init_path>` exits 0.
    check: *const fn (ctx: *anyopaque, init_path: []const u8) bool,
    /// True when `rex config reload` exits 0.
    reload: *const fn (ctx: *anyopaque) bool,
    /// Waits `ms` milliseconds; false when the attempt was cancelled.
    pause: *const fn (ctx: *anyopaque, ms: u64) bool,
};

pub const Paths = struct {
    config_dir: []const u8, // Rex's config folder, absolute (holds init.lua)
    state_dir: []const u8, // fx's own folder for this feature: <fx home>/rex, absolute
    sessions_dir: []const u8, // real path of fx's sessions/v2 folder
    exe_path: ?[]const u8, // fx's own absolute path, or null
};

const record_wait_attempts: usize = 10;
const record_wait_ms: u64 = 200;
const max_small_file_bytes: usize = 64 * 1024;
const max_backup_suffix: usize = 100;

const trace_scope = "rex_rule";
const init_name = "init.lua";
const fx_lua_name = "fx.lua";
const lock_name = "lock";
const state_name = "state.json";
const backup_name_prefix = "init.lua.backup-";
const added_key = "added";
const gave_up_key = "gave_up";
const created_init_key = "created_init";
const told_key = "told";
const owner_write_mode = 0o200;
const private_file_mode = std.Io.File.Permissions.fromMode(0o600);
const private_dir_mode = std.Io.File.Permissions.fromMode(0o700);

pub fn run(alloc: std.mem.Allocator, rex: Rex, paths: Paths, pid: u32, setting_on: bool) Outcome {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return runInArena(arena.allocator(), rex, paths, pid, setting_on) catch |err| {
        return traced(.skipped, @errorName(err));
    };
}

fn runInArena(a: std.mem.Allocator, rex: Rex, paths: Paths, pid: u32, setting_on: bool) !Outcome {
    const io = io_mod.getIo();
    const files = try Files.init(a, paths);
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, paths.state_dir, private_dir_mode);

    // A FIFO or another non-regular lock file fails with DurablePathUnsafe at once; run() traces it as skipped.
    // A link is never followed, so a dangling link cannot create a file at its target.
    var lock_file = try io_mod.openRegularFileForAppendAbsolute(files.lock_path, .no_follow);
    defer lock_file.close(io);
    const locked = try lock_file.tryLock(io, .exclusive);
    if (!locked) return traced(.skipped, "lock busy");
    defer lock_file.unlock(io);

    const state = try readState(a, files.state_path);
    if (setting_on and contains(state.gave_up, files.config_dir)) {
        return traced(.skipped, "gave up on this config folder");
    }

    var record: plan.RecordState = .none;
    if (setting_on) {
        record = (try waitForRecord(a, rex, pid, isDecided)) orelse {
            return traced(.none, "cancelled while Rex answered");
        };
    }
    const observed = try observe(a, rex, files);
    const step = plan.decide(.{
        .setting_on = setting_on,
        .added_before = contains(state.added, files.config_dir),
        .record = record,
        .init = observed.init.state,
        .line = observed.init.line,
        .mentions_fx_rule = observed.init.mentions_fx_rule,
        .fx_lua = observed.fx_lua,
        .check_ok = observed.check_ok,
    });
    return switch (step) {
        .skip => |reason| skipRule(a, files, state, reason),
        .add => addRule(a, rex, files, paths, pid, observed, state),
        .remove => removeRule(a, rex, files, observed, state),
    };
}

/// Skips the run. The person hears once per config folder that only they can add the rule.
fn skipRule(a: std.mem.Allocator, files: Files, state: State, reason: plan.Skip) !Outcome {
    const skipped = traced(.skipped, @tagName(reason));
    const blocked: Outcome = switch (reason) {
        .init_read_only => .blocked_read_only,
        .init_not_plain => .blocked_link,
        else => return skipped,
    };
    if (contains(state.told, files.config_dir)) return skipped;
    var next_state = state;
    next_state.told = try withEntry(a, state.told, files.config_dir);
    // An unsaved state would repeat the notice at every start.
    saveState(a, files.state_path, next_state) catch |err| {
        traceStep("save state.json", err);
        return skipped;
    };
    return blocked;
}

/// The file that a linked init.lua leads to, or `init_path` itself when it is no
/// link or leads nowhere. fx edits that file, so the link stays.
fn editableInitPath(a: std.mem.Allocator, init_path: []const u8) ![]const u8 {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), init_path, .{ .follow_symlinks = false }) catch return init_path;
    if (stat.kind != .sym_link) return init_path;
    return io_mod.realpathAlloc(a, init_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => init_path,
    };
}

/// The file paths fx touches, all absolute and owned by the run's arena.
const Files = struct {
    config_dir: []const u8,
    /// The path Rex loads. Rex finds fx.lua next to it, so checks use this path.
    init_path: []const u8,
    /// The file fx reads and writes: `init_path`, or the file it links to.
    init_file_path: []const u8,
    fx_lua_path: []const u8,
    state_dir: []const u8,
    lock_path: []const u8,
    state_path: []const u8,

    fn init(a: std.mem.Allocator, paths: Paths) !Files {
        const init_path = try std.Io.Dir.path.join(a, &.{ paths.config_dir, init_name });
        return .{
            .config_dir = paths.config_dir,
            .init_path = init_path,
            .init_file_path = try editableInitPath(a, init_path),
            .fx_lua_path = try std.Io.Dir.path.join(a, &.{ paths.config_dir, fx_lua_name }),
            .state_dir = paths.state_dir,
            .lock_path = try std.Io.Dir.path.join(a, &.{ paths.state_dir, lock_name }),
            .state_path = try std.Io.Dir.path.join(a, &.{ paths.state_dir, state_name }),
        };
    }
};

const State = struct {
    added: []const []const u8 = &.{},
    gave_up: []const []const u8 = &.{},
    /// Config folders whose init.lua fx created, so removing the rule may delete it.
    created_init: []const []const u8 = &.{},
    /// Config folders whose person fx told to add the rule by hand.
    told: []const []const u8 = &.{},
};

fn readState(a: std.mem.Allocator, path: []const u8) !State {
    const bytes = switch (try readPlain(a, path, max_small_file_bytes)) {
        .file => |file| file.bytes,
        else => return .{},
    };
    return parseState(a, bytes);
}

/// A state file that does not parse counts as empty.
fn parseState(a: std.mem.Allocator, bytes: []const u8) !State {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    const object = switch (root) {
        .object => |object| object,
        else => return .{},
    };
    const added = (try stringList(a, object, added_key)) orelse return .{};
    const gave_up = (try stringList(a, object, gave_up_key)) orelse return .{};
    const created_init = (try stringList(a, object, created_init_key)) orelse return .{};
    const told = (try stringList(a, object, told_key)) orelse return .{};
    return .{ .added = added, .gave_up = gave_up, .created_init = created_init, .told = told };
}

fn stringList(a: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) !?[]const []const u8 {
    const value = object.get(key) orelse return &.{};
    const items = switch (value) {
        .array => |array| array.items,
        else => return null,
    };
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *slot| {
        slot.* = switch (item) {
            .string => |text| text,
            else => return null,
        };
    }
    return out;
}

fn saveState(a: std.mem.Allocator, path: []const u8, state: State) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(.{
        .added = state.added,
        .gave_up = state.gave_up,
        .created_init = state.created_init,
        .told = state.told,
    }, .{}, &out.writer);
    try writeReplacingPrivate(a, path, out.written());
}

fn saveStateLogged(a: std.mem.Allocator, path: []const u8, state: State) void {
    saveState(a, path, state) catch |err| traceStep("save state.json", err);
}

fn contains(list: []const []const u8, entry: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, entry)) return true;
    }
    return false;
}

fn withEntry(a: std.mem.Allocator, list: []const []const u8, entry: []const u8) ![]const []const u8 {
    if (contains(list, entry)) return list;
    const next = try a.alloc([]const u8, list.len + 1);
    @memcpy(next[0..list.len], list);
    next[list.len] = entry;
    return next;
}

fn withoutEntry(a: std.mem.Allocator, list: []const []const u8, entry: []const u8) ![]const []const u8 {
    var next: std.ArrayList([]const u8) = .empty;
    for (list) |item| {
        if (!std.mem.eql(u8, item, entry)) try next.append(a, item);
    }
    return next.toOwnedSlice(a);
}

/// Waits for Rex's record to satisfy `stop`, up to `record_wait_attempts` reads.
/// Returns the last state read, or null when a pause was cancelled.
fn waitForRecord(
    a: std.mem.Allocator,
    rex: Rex,
    pid: u32,
    stop: *const fn (plan.RecordState) bool,
) !?plan.RecordState {
    var attempt: usize = 0;
    while (true) {
        attempt += 1;
        const state = try readRecord(a, rex, pid);
        if (stop(state) or attempt == record_wait_attempts) return state;
        if (!rex.pause(rex.ctx, record_wait_ms)) return null;
    }
}

fn readRecord(a: std.mem.Allocator, rex: Rex, pid: u32) !plan.RecordState {
    const buf = try a.alloc(u8, records.max_answer_bytes);
    const answer = rex.records(rex.ctx, buf) orelse return .none;
    return records.ownRecord(a, answer, pid);
}

fn isDecided(state: plan.RecordState) bool {
    return state != .none;
}

fn isTrusted(state: plan.RecordState) bool {
    return state == .trusted;
}

const InitView = struct {
    state: plan.InitState,
    /// init.lua's bytes when it is plain; null otherwise.
    bytes: ?[]const u8 = null,
    line: plan.LineState = .absent,
    mentions_fx_rule: bool = false,
};

const Observed = struct {
    init: InitView,
    fx_lua: plan.FxLuaState,
    check_ok: bool,
};

fn observe(a: std.mem.Allocator, rex: Rex, files: Files) !Observed {
    const init = try observeInit(a, files);
    return .{
        .init = init,
        .fx_lua = try observeFxLua(a, files.fx_lua_path),
        .check_ok = init.state != .plain or rex.check(rex.ctx, files.init_path),
    };
}

fn observeInit(a: std.mem.Allocator, files: Files) !InitView {
    switch (folderState(files.config_dir)) {
        .missing => return .{ .state = .missing },
        .not_folder => return .{ .state = .not_plain },
        .folder => {},
    }
    return switch (try readPlain(a, files.init_file_path, plan.max_init_bytes)) {
        .missing => .{ .state = .missing },
        .not_plain => .{ .state = .not_plain },
        .too_big => .{ .state = .too_big },
        .file => |file| plainInit(std.Io.Dir.path.dirname(files.init_file_path) orelse "/", file.permissions, file.bytes),
    };
}

fn plainInit(folder: []const u8, permissions: std.Io.File.Permissions, bytes: []const u8) InitView {
    if ((permissions.toMode() & owner_write_mode) == 0 or !writable(folder)) {
        return .{ .state = .read_only };
    }
    if (!plan.isText(bytes)) return .{ .state = .not_text };
    return .{
        .state = .plain,
        .bytes = bytes,
        .line = plan.scanLine(bytes),
        .mentions_fx_rule = plan.mentionsFxRule(bytes),
    };
}

fn observeFxLua(a: std.mem.Allocator, path: []const u8) !plan.FxLuaState {
    return (try readFxLuaNow(a, path)).state;
}

const FxLuaNow = struct {
    state: plan.FxLuaState,
    /// fx.lua's text when fx owns it, so an undo can put it back.
    own_bytes: ?[]const u8 = null,
};

fn readFxLuaNow(a: std.mem.Allocator, path: []const u8) !FxLuaNow {
    return switch (try readPlain(a, path, max_small_file_bytes)) {
        .missing => .{ .state = .missing },
        .not_plain => .{ .state = .not_plain },
        .too_big => .{ .state = .foreign },
        .file => |file| if (plan.isOurFxLua(file.bytes))
            .{ .state = .ours, .own_bytes = file.bytes }
        else
            .{ .state = .foreign },
    };
}

const Folder = enum { missing, folder, not_folder };

/// Looks at the path itself: a symlink to a folder is `.not_folder`.
fn folderState(path: []const u8) Folder {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound => .missing,
            else => .not_folder,
        };
    };
    return if (stat.kind == .directory) .folder else .not_folder;
}

fn writable(path: []const u8) bool {
    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{ .write = true }) catch return false;
    return true;
}

const Plain = union(enum) {
    missing,
    not_plain,
    too_big,
    file: PlainFile,
};

const PlainFile = struct {
    permissions: std.Io.File.Permissions,
    bytes: []u8,
};

/// Reads a regular file without following a symlink. Anything else, including a
/// read that fails, is `.not_plain`. Only an allocation failure is an error.
fn readPlain(a: std.mem.Allocator, path: []const u8, max_bytes: usize) !Plain {
    const io = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        return switch (err) {
            error.FileNotFound => .missing,
            else => .not_plain,
        };
    };
    defer file.close(io);
    const stat = file.stat(io) catch return .not_plain;
    if (stat.size > max_bytes) return .too_big;
    const bytes = io_mod.readFileToEnd(a, &file, max_bytes + 1) catch |err| {
        return switch (err) {
            error.StreamTooLong => .too_big,
            error.OutOfMemory => err,
            else => .not_plain,
        };
    };
    return .{ .file = .{ .permissions = stat.permissions, .bytes = bytes } };
}

/// Re-reads init.lua and compares it with what the run observed. `original` is
/// null when the file was missing. An init.lua that leads to another file now has changed.
fn initUnchanged(a: std.mem.Allocator, files: Files, original: ?[]const u8) !bool {
    const file_path_now = try editableInitPath(a, files.init_path);
    if (!std.mem.eql(u8, file_path_now, files.init_file_path)) return false;
    return switch (try readPlain(a, files.init_file_path, plan.max_init_bytes)) {
        .missing => original == null,
        .file => |file| if (original) |bytes| std.mem.eql(u8, file.bytes, bytes) else false,
        .not_plain, .too_big => false,
    };
}

/// What the add path changed, so a rollback knows what to undo.
const Edit = struct {
    alloc: std.mem.Allocator,
    rex: Rex,
    files: Files,
    /// init.lua's bytes before fx touched it; null when the file was missing.
    original: ?[]const u8,
    fx_lua_created: bool = false,
    /// fx replaced its own fx.lua: `fx_lua_prior` is the text it held, `fx_lua_text` what fx wrote.
    fx_lua_replaced: bool = false,
    fx_lua_prior: []const u8 = &.{},
    fx_lua_text: []const u8 = &.{},
    init_written: bool = false,
    /// This attempt's backup of init.lua, if it made one.
    backup_path: ?[]const u8 = null,
};

fn addRule(
    a: std.mem.Allocator,
    rex: Rex,
    files: Files,
    paths: Paths,
    pid: u32,
    observed: Observed,
    state: State,
) Outcome {
    var edit: Edit = .{ .alloc = a, .rex = rex, .files = files, .original = observed.init.bytes };
    return addRuleEdits(&edit, paths, pid, observed, state) catch |err| {
        if (!edit.fx_lua_created and !edit.fx_lua_replaced and !edit.init_written) return traced(.skipped, @errorName(err));
        rollback(&edit);
        return traced(.rolled_back, @errorName(err));
    };
}

fn addRuleEdits(edit: *Edit, paths: Paths, pid: u32, observed: Observed, state: State) !Outcome {
    const a = edit.alloc;
    const files = edit.files;
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), files.config_dir);
    // The person may have made their own fx.lua since fx looked, so look again before
    // writing: fx never writes over a file it does not own. fx's own old text is kept,
    // so an undo can put it back.
    const fx_lua_now = try readFxLuaNow(a, files.fx_lua_path);
    if (fx_lua_now.state != observed.fx_lua) {
        return traced(.skipped, "fx.lua changed while fx worked");
    }
    const text = try writeFxLua(a, files, paths);
    edit.fx_lua_created = observed.fx_lua == .missing;
    if (fx_lua_now.own_bytes) |prior| {
        edit.fx_lua_replaced = true;
        edit.fx_lua_prior = prior;
        edit.fx_lua_text = text;
    }
    if (edit.original) |bytes| edit.backup_path = try writeBackup(a, files.state_dir, bytes);

    const unchanged = try initUnchanged(a, files, edit.original);
    if (!unchanged) {
        if (edit.fx_lua_created) _ = deleteOwnFxLua(a, files.fx_lua_path, "undo fx.lua");
        _ = restoreFxLua(edit);
        // fx did not write init.lua, so this attempt's backup is not needed.
        if (edit.backup_path) |path| deleteIfPresent(path) catch |err| traceStep("delete backup", err);
        return traced(.skipped, "init.lua changed while fx worked");
    }

    const next = try withRuleLine(a, edit.original);
    if (!std.mem.eql(u8, next, edit.original orelse "")) {
        try io_mod.writeFileAtomic(a, files.init_file_path, next);
        edit.init_written = true;
    }

    if (!edit.rex.check(edit.rex.ctx, files.init_path)) {
        rollback(edit);
        try markGaveUp(a, files, state);
        return traced(.rolled_back, "rex config check failed after the edit");
    }
    if (!edit.rex.reload(edit.rex.ctx)) {
        rollback(edit);
        return traced(.rolled_back, "rex config reload failed");
    }

    // A cancel at exit keeps the rule in place, as after a crash; the next start checks it.
    const verdict = (try waitForRecord(a, edit.rex, pid, isTrusted)) orelse {
        return traced(.none, "cancelled while Rex verified the rule");
    };
    var next_state = state;
    switch (verdict) {
        .trusted => {
            next_state.added = try withEntry(a, state.added, files.config_dir);
            if (edit.original == null and edit.init_written) {
                next_state.created_init = try withEntry(a, state.created_init, files.config_dir);
            }
            saveStateLogged(a, files.state_path, next_state);
            if (edit.init_written) return traced(.added, "rule added");
            return traced(.verified, "rule already in place");
        },
        .none => {
            rollback(edit);
            return traced(.rolled_back, "Rex gave no answer for fx after reload");
        },
        .no_rule, .other => {
            rollback(edit);
            try markGaveUp(a, files, state);
            return traced(.rolled_back, "record not trusted after reload");
        },
    }
}

/// Records that Rex did not trust fx's rule, so later starts skip this config folder.
fn markGaveUp(a: std.mem.Allocator, files: Files, state: State) !void {
    var next_state = state;
    next_state.gave_up = try withEntry(a, state.gave_up, files.config_dir);
    saveStateLogged(a, files.state_path, next_state);
}

/// Undoes the add path's changes. Each step is best effort: the run has already failed.
/// init.lua is not restored from the backup, because the person may have edited it
/// during the attempt. Only fx's line is taken out of the text that is there now.
/// When the file steps all work, the attempt's backup goes too. A failed reload is
/// only logged, so it does not keep the backup.
fn rollback(edit: *Edit) void {
    var files_restored = true;
    if (edit.init_written) {
        const fx_created_init = edit.original == null;
        removeOwnLine(edit.alloc, edit.files.init_file_path, fx_created_init) catch |err| {
            traceStep("remove our line", err);
            files_restored = false;
        };
    }
    if (edit.fx_lua_created and !deleteOwnFxLua(edit.alloc, edit.files.fx_lua_path, "delete fx.lua")) {
        files_restored = false;
    }
    if (!restoreFxLua(edit)) files_restored = false;
    _ = reloadRex(edit.rex, "rollback");
    if (files_restored) {
        if (edit.backup_path) |path| deleteIfPresent(path) catch |err| traceStep("delete backup", err);
    }
}

/// Takes fx's line out of init.lua as it is now. Leaves the file alone when the
/// line is gone or the file is no longer plain text. An emptied file is deleted
/// only when fx created it; the person's own empty file stays.
fn removeOwnLine(a: std.mem.Allocator, init_path: []const u8, fx_created_init: bool) !void {
    const bytes = switch (try readPlain(a, init_path, plan.max_init_bytes)) {
        .file => |file| file.bytes,
        else => {
            debug_trace.logf(trace_scope, "rollback left init.lua alone: it is no longer plain text", .{});
            return;
        },
    };
    if (plan.scanLine(bytes) != .ours) {
        debug_trace.logf(trace_scope, "rollback left init.lua alone: fx's line is not there", .{});
        return;
    }
    const buf = try a.alloc(u8, bytes.len);
    const next = plan.removeLine(bytes, buf);
    if (next.len == 0 and fx_created_init) return deleteIfPresent(init_path);
    try io_mod.writeFileAtomic(a, init_path, next);
}

fn removeRule(a: std.mem.Allocator, rex: Rex, files: Files, observed: Observed, state: State) Outcome {
    const original = observed.init.bytes orelse return traced(.skipped, "init.lua is not plain");
    return removeRuleEdits(a, rex, files, original, observed.fx_lua, state) catch |err| {
        return traced(.skipped, @errorName(err));
    };
}

/// An error before the write leaves init.lua as it was. After the write, fx's line
/// stays removed, so nothing is put back.
fn removeRuleEdits(
    a: std.mem.Allocator,
    rex: Rex,
    files: Files,
    original: []const u8,
    fx_lua: plan.FxLuaState,
    state: State,
) !Outcome {
    // The removal keeps its backup: only a rollback deletes one.
    _ = try writeBackup(a, files.state_dir, original);
    const unchanged = try initUnchanged(a, files, original);
    if (!unchanged) return traced(.skipped, "init.lua changed while fx worked");

    const buf = try a.alloc(u8, original.len);
    const removed = plan.removeLine(original, buf);
    const is_link = !std.mem.eql(u8, files.init_path, files.init_file_path);
    if (removed.len == 0 and !is_link and contains(state.created_init, files.config_dir)) {
        // fx created the file and our line was all of it, so the file goes back to
        // missing. There is no file left to check.
        try deleteIfPresent(files.init_path);
    } else {
        try io_mod.writeFileAtomic(a, files.init_file_path, removed);
        if (!rex.check(rex.ctx, files.init_path)) {
            debug_trace.logf(trace_scope, "rex config check failed after the removal, fx's line stays removed", .{});
        }
    }

    if (fx_lua == .ours) _ = deleteOwnFxLua(a, files.fx_lua_path, "delete fx.lua");
    _ = reloadRex(rex, "after the removal");
    var next_state = state;
    next_state.added = try withoutEntry(a, state.added, files.config_dir);
    next_state.created_init = try withoutEntry(a, state.created_init, files.config_dir);
    saveStateLogged(a, files.state_path, next_state);
    return traced(.removed, "rule removed");
}

/// The rule's text for init.lua: the require line on a new file, else our line added.
fn withRuleLine(a: std.mem.Allocator, original: ?[]const u8) ![]const u8 {
    const text = original orelse return plan.require_line ++ "\n";
    const buf = try a.alloc(u8, plan.addedLen(text));
    return plan.addLine(text, buf);
}

/// Writes fx.lua and returns the text it wrote.
fn writeFxLua(a: std.mem.Allocator, files: Files, paths: Paths) ![]const u8 {
    const buf = try a.alloc(u8, max_small_file_bytes);
    const text = plan.fxLua(buf, paths.exe_path, paths.sessions_dir) orelse return error.FxLuaTooLarge;
    try io_mod.writeFileAtomic(a, files.fx_lua_path, text);
    return text;
}

/// Puts back the fx.lua text that fx replaced, but only while the file still holds
/// the text this attempt wrote. Any other change since then stays. Returns false
/// only when the restore write fails.
fn restoreFxLua(edit: *Edit) bool {
    if (!edit.fx_lua_replaced) return true;
    const path = edit.files.fx_lua_path;
    const now = readPlain(edit.alloc, path, max_small_file_bytes) catch |err| {
        traceStep("read fx.lua for restore", err);
        return true;
    };
    const holds_our_text = switch (now) {
        .file => |file| std.mem.eql(u8, file.bytes, edit.fx_lua_text),
        else => false,
    };
    if (!holds_our_text) {
        debug_trace.logf(trace_scope, "kept fx.lua: changed since fx wrote it", .{});
        return true;
    }
    // The same writer as writeFxLua, so fx.lua keeps the mode it had.
    io_mod.writeFileAtomic(edit.alloc, path, edit.fx_lua_prior) catch |err| {
        traceStep("restore fx.lua", err);
        return false;
    };
    edit.fx_lua_replaced = false;
    return true;
}

/// Copies init.lua's bytes to a new, private file and returns its path.
fn writeBackup(a: std.mem.Allocator, state_dir: []const u8, bytes: []const u8) ![]const u8 {
    return writeBackupAt(a, state_dir, bytes, io_mod.milliTimestamp());
}

/// Names the backup `init.lua.backup-<ms>`. A name already taken, such as by a
/// backup in the same millisecond, gets `-1`, `-2`, ... up to `max_backup_suffix`,
/// so a run never overwrites a backup.
fn writeBackupAt(a: std.mem.Allocator, state_dir: []const u8, bytes: []const u8, ms: i64) ![]const u8 {
    const io = io_mod.getIo();
    var suffix: usize = 0;
    while (suffix <= max_backup_suffix) : (suffix += 1) {
        const name = if (suffix == 0)
            try fmt_rt.allocPrint(a, "{s}{d}", .{ backup_name_prefix, ms })
        else
            try fmt_rt.allocPrint(a, "{s}{d}-{d}", .{ backup_name_prefix, ms, suffix });
        const path = try std.Io.Dir.path.join(a, &.{ state_dir, name });
        const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = private_file_mode }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        file.close(io);
        try io_mod.writeFileAtomic(a, path, bytes);
        return path;
    }
    return error.TooManyBackups;
}

/// Replaces a file that fx owns and keeps private. A missing file is first created
/// with mode 0o600, because the atomic write copies an existing file's mode. The
/// open never waits, and it never follows a link: a dangling link would otherwise
/// create a file at its target before the rename replaces the link. A FIFO or other
/// non-regular file fails here, before the rename.
fn writeReplacingPrivate(a: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    (try io_mod.openRegularFileForAppendAbsolute(path, .no_follow)).close(io_mod.getIo());
    try io_mod.writeFileAtomic(a, path, bytes);
}

/// Deletes fx.lua only while it is still fx's own. The person may have written
/// their own file over it since fx wrote or last read it. False when the delete failed.
fn deleteOwnFxLua(a: std.mem.Allocator, path: []const u8, step: []const u8) bool {
    const still_ours = (observeFxLua(a, path) catch .foreign) == .ours;
    if (!still_ours) {
        debug_trace.logf(trace_scope, "kept fx.lua: it is no longer fx's own step={s}", .{step});
        return true;
    }
    deleteIfPresent(path) catch |err| {
        traceStep(step, err);
        return false;
    };
    return true;
}

fn deleteIfPresent(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

fn reloadRex(rex: Rex, why: []const u8) bool {
    const ok = rex.reload(rex.ctx);
    if (!ok) debug_trace.logf(trace_scope, "rex config reload failed why={s}", .{why});
    return ok;
}

fn traceStep(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "step failed step={s} error={s}", .{ step, @errorName(err) });
}

/// Traces the outcome and its reason. Never pass file contents or Rex's answer as a reason.
fn traced(outcome: Outcome, reason: []const u8) Outcome {
    debug_trace.logf(trace_scope, "outcome={s} reason={s}", .{ @tagName(outcome), reason });
    return outcome;
}

const testing = std.testing;
const test_pid: u32 = 4242;
const original_text = "-- mine\n";
const user_line = "-- added by the user\n";
const foreign_fx_lua_text = "-- the person's own fx.lua\n";
const max_test_bytes: usize = 64 * 1024;

const FakeRex = struct {
    pid: u32,
    /// Rex's answer about fx's record before and after a successful reload.
    before: plan.RecordState,
    after: plan.RecordState,
    check_mode: CheckMode = .always_ok,
    /// A user edit the next check makes to init.lua once it has read fx's line,
    /// or, for `append_line_before_edit`, while fx's line is not there yet.
    user_edit: UserEdit = .none,
    /// A path where the next check writes the person's own fx.lua, once.
    foreign_fx_lua_at: ?[]const u8 = null,
    /// The check call from which the person's file is written: the first one by default.
    foreign_fx_lua_on_check: usize = 1,
    /// A link that the next check points at another file, once.
    relink: ?Relink = null,
    null_answers: NullAnswers = .never,
    reload_ok: bool = true,
    /// Makes each pause after a successful reload report a cancel.
    pause_cancels_after_reload: bool = false,
    reloaded: bool = false,
    check_calls: usize = 0,
    reload_calls: usize = 0,
    pause_calls: usize = 0,

    const Relink = struct { link: []const u8, target: []const u8 };
    const CheckMode = enum { always_ok, always_fail, fail_on_broken_text, fail_on_our_line, pass_first_check };
    const UserEdit = enum { none, append_line, append_line_before_edit, remove_our_line };
    /// When Rex gives no answer: never, always, or only after a successful reload.
    const NullAnswers = enum { never, always, after_reload };

    fn rex(self: *FakeRex) Rex {
        return .{
            .ctx = self,
            .records = recordsFn,
            .check = checkFn,
            .reload = reloadFn,
            .pause = pauseFn,
        };
    }

    fn from(ctx: *anyopaque) *FakeRex {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordsFn(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self = from(ctx);
        const silent = switch (self.null_answers) {
            .never => false,
            .always => true,
            .after_reload => self.reloaded,
        };
        if (silent) return null;
        return answerJson(out, if (self.reloaded) self.after else self.before, self.pid);
    }

    fn checkFn(ctx: *anyopaque, init_path: []const u8) bool {
        const self = from(ctx);
        self.check_calls += 1;
        var buf: [16 * 1024]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), init_path, &buf) catch return false;
        const verdict = switch (self.check_mode) {
            .always_ok => true,
            .always_fail => false,
            .fail_on_broken_text => std.mem.find(u8, text, "BROKEN") == null,
            .fail_on_our_line => std.mem.find(u8, text, plan.require_line) == null,
            .pass_first_check => self.check_calls == 1,
        };
        self.editDuringCheck(init_path, text);
        if (self.relink) |relink| {
            deleteIfPresent(relink.link) catch @panic("old link failed to delete");
            std.Io.Dir.cwd().symLink(io_mod.getIo(), relink.target, relink.link, .{}) catch @panic("new link failed");
            self.relink = null;
        }
        if (self.foreign_fx_lua_at) |path| {
            if (self.check_calls >= self.foreign_fx_lua_on_check) {
                writeTestFile(path, foreign_fx_lua_text) catch @panic("foreign fx.lua failed to write");
                self.foreign_fx_lua_at = null;
            }
        }
        return verdict;
    }

    /// Plays the user edit once, while the check runs. Most edits wait for a check
    /// that has read fx's line, so the verdict is about fx's text;
    /// `append_line_before_edit` plays in observe's check, before fx's edit.
    fn editDuringCheck(self: *FakeRex, init_path: []const u8, text: []const u8) void {
        if (self.user_edit == .none) return;
        const has_our_line = std.mem.find(u8, text, plan.require_line) != null;
        if (has_our_line == (self.user_edit == .append_line_before_edit)) return;
        var out: [16 * 1024]u8 = undefined;
        const edited: []const u8 = switch (self.user_edit) {
            .none => return,
            .append_line, .append_line_before_edit => fmt_rt.bufPrint(&out, "{s}{s}", .{ text, user_line }) catch @panic("user edit does not fit"),
            .remove_our_line => plan.removeLine(text, &out),
        };
        writeTestFile(init_path, edited) catch @panic("user edit failed to write");
        self.user_edit = .none;
    }

    fn reloadFn(ctx: *anyopaque) bool {
        const self = from(ctx);
        self.reload_calls += 1;
        if (!self.reload_ok) return false;
        self.reloaded = true;
        return true;
    }

    fn pauseFn(ctx: *anyopaque, _: u64) bool {
        const self = from(ctx);
        self.pause_calls += 1;
        return !(self.pause_cancels_after_reload and self.reloaded);
    }
};

fn answerJson(out: []u8, state: plan.RecordState, pid: u32) ?[]const u8 {
    const body = switch (state) {
        .none => return fmt_rt.bufPrint(out, "{{\"records\":[]}}", .{}) catch null,
        .trusted => "\"trusted\":true",
        .no_rule => "\"trusted\":false,\"untrusted_reason\":\"no_rule\"",
        .other => "\"trusted\":false,\"untrusted_reason\":\"command_changed\"",
    };
    return fmt_rt.bufPrint(out, "{{\"records\":[{{\"owner\":{{\"pid\":{d}}},{s}}}]}}", .{ pid, body }) catch null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    paths: Paths,

    fn create() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
        return .{
            .tmp = tmp,
            .arena = arena,
            .paths = .{
                .config_dir = try fmt_rt.allocPrint(a, "{s}/rex", .{root}),
                .state_dir = try fmt_rt.allocPrint(a, "{s}/fx/rex", .{root}),
                .sessions_dir = try fmt_rt.allocPrint(a, "{s}/fx/sessions/v2", .{root}),
                .exe_path = "/Users/example/.local/bin/fx",
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn alloc(self: *Fixture) std.mem.Allocator {
        return self.arena.allocator();
    }
};

fn pathIn(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ dir, name });
}

fn makeDir(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), path);
}

fn writeTestFile(path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = path, .data = bytes });
}

fn readTestFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, a, .limited(max_test_bytes));
}

fn expectFile(a: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    const bytes = try readTestFile(a, path);
    try testing.expectEqualStrings(expected, bytes);
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

fn stateLists(a: std.mem.Allocator, state_path: []const u8, key: []const u8, entry: []const u8) !bool {
    const bytes = try readTestFile(a, state_path);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    const items = root.object.get(key).?.array.items;
    for (items) |item| {
        if (std.mem.eql(u8, item.string, entry)) return true;
    }
    return false;
}

test "rex apply: fresh config adds the rule and verifies it" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, plan.require_line ++ "\n");
    var buf: [1024]u8 = undefined;
    try expectFile(a, fx_lua, plan.fxLua(&buf, p.exe_path, p.sessions_dir).?);
    try testing.expect(try stateLists(a, state, added_key, p.config_dir));
    try testing.expectEqual(@as(usize, 1), rex_state.reload_calls);
}

test "rex apply: existing init.lua gets our line at the end" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const old = "rex.set(\"resume.trust.claude.dir\", \"~/code\")\nrex.bind(\"cmd+d\", \"pane.split\")\n";
    try makeDir(p.config_dir);
    try writeTestFile(init, old);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, old ++ plan.require_line ++ "\n");
}

test "rex apply: a broken config is left alone" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const broken = "rex.set(\"BROKEN\", {})\n";
    try makeDir(p.config_dir);
    try writeTestFile(init, broken);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .fail_on_broken_text };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, broken);
    try testing.expect(!fileExists(fx_lua));
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "rex apply: a failed check after the write rolls back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .fail_on_our_line };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a failed reload rolls back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .reload_ok = false };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expectEqual(@as(usize, 2), rex_state.reload_calls);
}

test "rex apply: a user line added during the attempt survives the rollback" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .check_mode = .fail_on_our_line,
        .user_edit = .append_line,
    };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text ++ user_line);
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a rule line the user removed during the attempt is not added back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .check_mode = .fail_on_our_line,
        .user_edit = .remove_our_line,
    };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!try stateLists(a, state, added_key, p.config_dir));
    try testing.expect(try stateLists(a, state, gave_up_key, p.config_dir));
}

test "rex apply: a record that stays no_rule rolls back and gives up" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .no_rule };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(try stateLists(a, state, gave_up_key, p.config_dir));
    try testing.expectEqual(@as(usize, 2), rex_state.reload_calls);

    const state_before = try readTestFile(a, state);
    const reloads_before = rex_state.reload_calls;
    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try expectFile(a, state, state_before);
    try testing.expectEqual(reloads_before, rex_state.reload_calls);
}

test "rex apply: no answer after reload rolls back without giving up" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .null_answers = .after_reload };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!fileExists(state));

    rex_state.reloaded = false;
    rex_state.null_answers = .never;
    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text ++ plan.require_line ++ "\n");
    try testing.expect(try stateLists(a, state, added_key, p.config_dir));
    try testing.expect(!try stateLists(a, state, gave_up_key, p.config_dir));
}

test "rex apply: turning the setting off does not wait for Rex's record" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    rex_state.null_answers = .always;
    rex_state.pause_calls = 0;
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try testing.expectEqual(@as(usize, 0), rex_state.pause_calls);
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a read-only init.lua is told once and stays" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    var file = try std.Io.Dir.cwd().createFile(io_mod.getIo(), init, .{ .permissions = std.Io.File.Permissions.fromMode(0o444) });
    try file.writeStreamingAll(io_mod.getIo(), original_text);
    file.close(io_mod.getIo());
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.blocked_read_only, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a linked init.lua keeps its link, and fx edits the file it leads to" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const target = try pathIn(a, p.config_dir, "target.lua");
    try makeDir(p.config_dir);
    try writeTestFile(target, original_text);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, init, .{});
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, target, original_text ++ plan.require_line ++ "\n");
    try expectLink(init);
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, target, original_text);
    try expectLink(init);
}

test "rex apply: a link pointed at another file while fx works changes neither file" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const first = try pathIn(a, p.config_dir, "first.lua");
    const second = try pathIn(a, p.config_dir, "second.lua");
    try makeDir(p.config_dir);
    try writeTestFile(first, original_text);
    try writeTestFile(second, original_text);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), first, init, .{});
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .relink = .{ .link = init, .target = second },
    };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, first, original_text);
    try expectFile(a, second, original_text);
    try testing.expect(!fileExists(try pathIn(a, p.config_dir, fx_lua_name)));
    // The next start adds the rule to the file the link leads to now.
    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, first, original_text);
    try expectFile(a, second, original_text ++ plan.require_line ++ "\n");
}

test "rex apply: a rollback puts the file behind a linked init.lua back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const target = try pathIn(a, p.config_dir, "target.lua");
    try makeDir(p.config_dir);
    try writeTestFile(target, original_text);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, init, .{});
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .fail_on_our_line };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, target, original_text);
    try expectLink(init);
}

test "rex apply: a file fx created stays when the person moved it behind a link" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const target = try pathIn(a, p.config_dir, "target.lua");
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };
    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try std.Io.Dir.renameAbsolute(init, target, io_mod.getIo());
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, init, .{});

    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, target, "");
}

test "rex apply: a dangling init.lua link is told once and creates nothing" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const target = try pathIn(a, p.config_dir, "missing.lua");
    try makeDir(p.config_dir);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, init, .{});
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.blocked_link, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expect(!fileExists(target));
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

fn expectLink(path: []const u8) !void {
    const stat = try io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);
}

test "rex apply: a foreign fx.lua is skipped" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const foreign = "-- someone else's file\n";
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    try writeTestFile(fx_lua, foreign);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, foreign);
    try expectFile(a, init, original_text);
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "rex apply: an fx.lua the person writes while fx works is not written over" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    // observe sees no fx.lua; the person writes one during its check.
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .foreign_fx_lua_at = fx_lua };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, foreign_fx_lua_text);
    try expectFile(a, init, original_text);
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "rex apply: a rollback keeps an fx.lua the person wrote during the attempt" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    // No init.lua, so the first check is the one after fx's edit; the person writes
    // their own fx.lua during it, and the check fails, so fx rolls back.
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .check_mode = .fail_on_our_line,
        .foreign_fx_lua_at = fx_lua,
    };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, foreign_fx_lua_text);
    try testing.expect(!fileExists(init));
}

test "rex apply: the person's empty init.lua stays when the setting is turned off" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, "");
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expectEqual(plan.LineState.ours, plan.scanLine(try readTestFile(a, init)));
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, init, "");
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a rollback keeps the person's empty init.lua" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, "");
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .fail_on_our_line };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, "");
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: a rule the user removed stays removed" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    const state_json = try a.print("{{\"added\":[\"{s}\"],\"gave_up\":[]}}", .{p.config_dir});
    try writeTestFile(state, state_json);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
}

test "rex apply: turning the setting off removes our line" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!try stateLists(a, state, added_key, p.config_dir));
}

test "rex apply: a failed check after the removal keeps fx's line removed" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    rex_state.check_mode = .always_fail;
    const reloads_before = rex_state.reload_calls;
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!try stateLists(a, state, added_key, p.config_dir));
    try testing.expectEqual(reloads_before + 1, rex_state.reload_calls);
}

test "rex apply: a fresh install removed again deletes init.lua without a check" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, plan.require_line ++ "\n");
    const checks_before = rex_state.check_calls;
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    // observe checks the file once before the removal; the deleted file is never checked.
    try testing.expectEqual(checks_before + 1, rex_state.check_calls);
    try testing.expect(!fileExists(init));
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!try stateLists(a, state, added_key, p.config_dir));
}

test "rex apply: a held lock skips the run" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const lock_path = try pathIn(a, p.state_dir, lock_name);
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    var held = try std.Io.Dir.cwd().createFile(io_mod.getIo(), lock_path, .{ .truncate = false });
    defer held.close(io_mod.getIo());
    try testing.expect(try held.tryLock(io_mod.getIo(), .exclusive));
    defer held.unlock(io_mod.getIo());
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "a FIFO lock file skips the run at once, and the run never waits for a reader" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const lock_path = try pathIn(a, p.state_dir, lock_name);
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    const lock_z = try a.dupeSentinel(u8, lock_path, 0);
    try testing_fifo.makeFifo(lock_z.ptr);
    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(lock_z.ptr);
    defer guard.finish();
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    const outcome = run(a, rex_state.rex(), p, test_pid, true);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try testing.expectEqual(Outcome.skipped, outcome);
    try expectFile(a, init, original_text);
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "a regular lock file is created with mode 0600 and released after the run" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const lock_path = try pathIn(a, p.state_dir, lock_name);
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .trusted, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), lock_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    var lock_file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), lock_path, .{});
    defer lock_file.close(io_mod.getIo());
    try testing.expect(try lock_file.tryLock(io_mod.getIo(), .exclusive));
    lock_file.unlock(io_mod.getIo());
}

test "a FIFO state file fails the save at once, and the run ends with its edit kept" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    const state_z = try a.dupeSentinel(u8, state, 0);
    try testing_fifo.makeFifo(state_z.ptr);
    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(state_z.ptr);
    defer guard.finish();
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    const outcome = run(a, rex_state.rex(), p, test_pid, true);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try testing.expectEqual(Outcome.added, outcome);
    try expectFile(a, init, original_text ++ plan.require_line ++ "\n");
    try testing.expectEqual(@as(usize, 1), rex_state.reload_calls);
}

test "a new state file is created private and records the added folder" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const state = try pathIn(a, p.state_dir, state_name);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), state, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    try testing.expect(try stateLists(a, state, added_key, p.config_dir));
}

test "a dangling symlink at state.json fails the save with DurablePathUnsafe and creates no file at its target" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const state = try pathIn(a, p.state_dir, state_name);
    const target = try pathIn(a, p.config_dir, "state-target.json");
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, state, .{});

    try testing.expectError(error.DurablePathUnsafe, writeReplacingPrivate(a, state, "{}"));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), target, .{}));
}

test "a dangling symlink at state.json does not stop the run, and creates no file at its target" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const state = try pathIn(a, p.state_dir, state_name);
    const target = try pathIn(a, p.config_dir, "state-target.json");
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, state, .{});
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text ++ plan.require_line ++ "\n");
    try testing.expectEqual(@as(usize, 1), rex_state.reload_calls);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), target, .{}));
}

test "a dangling symlink at the lock path skips the run and creates no file at its target" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const lock_path = try pathIn(a, p.state_dir, lock_name);
    const target = try pathIn(a, p.config_dir, "lock-target");
    try makeDir(p.config_dir);
    try makeDir(p.state_dir);
    try writeTestFile(init, original_text);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), target, lock_path, .{});
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), target, .{}));
    try expectFile(a, init, original_text);
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "rex apply: a trusted record skips the run" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .trusted, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expect(!fileExists(state));
}

test "rex apply: CRLF init.lua without a final newline comes back as it was" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const crlf_text = "rex.set(\"a\", {})\r\nrex.bind(\"x\", \"y\")";
    try makeDir(p.config_dir);
    try writeTestFile(init, crlf_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.added, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, crlf_text ++ "\r\n" ++ plan.require_line);
    try testing.expectEqual(Outcome.removed, run(a, rex_state.rex(), p, test_pid, false));
    try expectFile(a, init, crlf_text);
}

/// Counts the files in `dir_path` whose names start with the backup prefix.
fn countBackups(dir_path: []const u8) !usize {
    const io = io_mod.getIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, backup_name_prefix)) count += 1;
    }
    return count;
}

test "rex apply: a backup name taken in the same millisecond gets a numbered suffix" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const state_dir = fx.paths.state_dir;
    try makeDir(state_dir);
    const ms: i64 = 1_700_000_000_000;
    const taken = try pathIn(a, state_dir, try a.print("{s}{d}", .{ backup_name_prefix, ms }));
    try writeTestFile(taken, "taken\n");

    const path = try writeBackupAt(a, state_dir, original_text, ms);
    try testing.expectEqualStrings(try pathIn(a, state_dir, try a.print("{s}{d}-1", .{ backup_name_prefix, ms })), path);
    try expectFile(a, path, original_text);
    try expectFile(a, taken, "taken\n");
}

test "rex apply: a check that fails after fx's edit gives up and keeps no backup" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .fail_on_our_line };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(try stateLists(a, state, gave_up_key, p.config_dir));
    try testing.expectEqual(@as(usize, 0), try countBackups(p.state_dir));

    const checks_before = rex_state.check_calls;
    const reloads_before = rex_state.reload_calls;
    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try testing.expectEqual(checks_before, rex_state.check_calls);
    try testing.expectEqual(reloads_before, rex_state.reload_calls);
}

test "rex apply: a reload that fails twice rolls back without giving up or keeping a backup" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    const state = try pathIn(a, p.state_dir, state_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .reload_ok = false };

    for (0..2) |_| {
        try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
        try expectFile(a, init, original_text);
        try testing.expect(!fileExists(fx_lua));
        try testing.expectEqual(@as(usize, 0), try countBackups(p.state_dir));
        if (fileExists(state)) try testing.expect(!try stateLists(a, state, gave_up_key, p.config_dir));
    }
    try testing.expectEqual(@as(usize, 4), rex_state.reload_calls);
}

test "rex apply: a cancel during verify keeps the rule in place and does not roll back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .none, .pause_cancels_after_reload = true };

    try testing.expectEqual(Outcome.none, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text ++ plan.require_line ++ "\n");
    var buf: [1024]u8 = undefined;
    try expectFile(a, fx_lua, plan.fxLua(&buf, p.exe_path, p.sessions_dir).?);
    try testing.expectEqual(@as(usize, 1), rex_state.reload_calls);
}

test "rex apply: init.lua changed before fx's edit skips the run and keeps no backup" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    // The person edits init.lua during observe's check, before fx writes anything to it.
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .user_edit = .append_line_before_edit };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text ++ user_line);
    try testing.expect(!fileExists(fx_lua));
    try testing.expectEqual(@as(usize, 0), try countBackups(p.state_dir));
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

test "rex apply: an fx.lua that cannot be written skips the run without a reload" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    var p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    try makeDir(p.config_dir);
    try writeTestFile(init, original_text);
    const long_exe = try a.alloc(u8, max_small_file_bytes + 1);
    @memset(long_exe, 'x');
    p.exe_path = long_exe;
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, init, original_text);
    try testing.expect(!fileExists(fx_lua));
    try testing.expectEqual(@as(usize, 0), rex_state.reload_calls);
}

/// fx.lua as an older fx wrote it: fx's own first line, for another exe path.
fn olderFxLua(buf: []u8, sessions_dir: []const u8) []const u8 {
    return plan.fxLua(buf, "/Users/example/old/fx", sessions_dir).?;
}

test "rex apply: a failed check after fx replaces its own fx.lua puts the old text back" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    var old_buf: [4096]u8 = undefined;
    const old_text = olderFxLua(&old_buf, p.sessions_dir);
    try makeDir(p.config_dir);
    try writeTestFile(init, plan.require_line ++ "\n");
    try writeTestFile(fx_lua, old_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .trusted, .check_mode = .pass_first_check };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, old_text);
    try expectFile(a, init, plan.require_line ++ "\n");
}

test "rex apply: an fx.lua fx replaced is put back when init.lua changes during the attempt" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    var old_buf: [4096]u8 = undefined;
    const old_text = olderFxLua(&old_buf, p.sessions_dir);
    try makeDir(p.config_dir);
    try writeTestFile(init, plan.require_line ++ "\n");
    try writeTestFile(fx_lua, old_text);
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .check_mode = .pass_first_check,
        .user_edit = .append_line,
    };

    try testing.expectEqual(Outcome.skipped, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, old_text);
    try expectFile(a, init, plan.require_line ++ "\n" ++ user_line);
}

test "rex apply: an fx.lua fx replaced is put back when the verify stays no_rule" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    var old_buf: [4096]u8 = undefined;
    const old_text = olderFxLua(&old_buf, p.sessions_dir);
    try makeDir(p.config_dir);
    try writeTestFile(init, plan.require_line ++ "\n");
    try writeTestFile(fx_lua, old_text);
    var rex_state: FakeRex = .{ .pid = test_pid, .before = .no_rule, .after = .no_rule };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, old_text);
    try expectFile(a, init, plan.require_line ++ "\n");
}

test "rex apply: a rollback keeps an fx.lua the person wrote over fx's replacement" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const a = fx.alloc();
    const p = fx.paths;
    const init = try pathIn(a, p.config_dir, init_name);
    const fx_lua = try pathIn(a, p.config_dir, fx_lua_name);
    var old_buf: [4096]u8 = undefined;
    const old_text = olderFxLua(&old_buf, p.sessions_dir);
    try makeDir(p.config_dir);
    try writeTestFile(init, plan.require_line ++ "\n");
    try writeTestFile(fx_lua, old_text);
    var rex_state: FakeRex = .{
        .pid = test_pid,
        .before = .no_rule,
        .after = .trusted,
        .check_mode = .pass_first_check,
        .foreign_fx_lua_at = fx_lua,
        .foreign_fx_lua_on_check = 2,
    };

    try testing.expectEqual(Outcome.rolled_back, run(a, rex_state.rex(), p, test_pid, true));
    try expectFile(a, fx_lua, foreign_fx_lua_text);
    try expectFile(a, init, plan.require_line ++ "\n");
}

test "rex apply folderState returns not_folder when parent or ancestor is a regular file" {
    const a = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    defer a.free(root);

    // Missing -> .missing.
    const missing_path = try std.Io.Dir.path.join(a, &.{ root, "missing", "rex" });
    defer a.free(missing_path);
    try testing.expectEqual(Folder.missing, folderState(missing_path));

    // Present directory -> .folder; present regular file -> .not_folder.
    try tmp.dir.createDirPath(io, "present/rex");
    const present_dir = try std.Io.Dir.path.join(a, &.{ root, "present", "rex" });
    defer a.free(present_dir);
    try testing.expectEqual(Folder.folder, folderState(present_dir));

    var plain = try tmp.dir.createFile(io, "present/plain", .{});
    plain.close(io);
    const present_file = try std.Io.Dir.path.join(a, &.{ root, "present", "plain" });
    defer a.free(present_file);
    try testing.expectEqual(Folder.not_folder, folderState(present_file));

    // Regular file in place of parent or higher ancestor -> .not_folder.
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);
    const parent_blocked = try std.Io.Dir.path.join(a, &.{ root, "blocker", "rex" });
    defer a.free(parent_blocked);
    try testing.expectEqual(Folder.not_folder, folderState(parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(a, &.{ root, "blocker", "sub", "rex" });
    defer a.free(ancestor_blocked);
    try testing.expectEqual(Folder.not_folder, folderState(ancestor_blocked));
}
