const std = @import("std");
const build_options = @import("build_options");
const experiment_build = @import("../config/experiment_build.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const doctor_runtime = @import("../cli/doctor_runtime.zig");
const error_words = @import("../shared/error_words.zig");
const io_mod = @import("../shared/io.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mode_contract = @import("../modes/mode_contract.zig");
const host_target = @import("../hosts/target.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_names = @import("../mcp/tool_names.zig");
const control_names = @import("../tooling/control_names.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const toolbox = @import("../tooling/toolbox.zig");
const session_codec = @import("../session/session_codec.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_json = @import("../session/session_json.zig");
const compactor = @import("../compactor/compactor.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const session_store = @import("../session/session_store.zig");
const session_list_text = @import("session_list_text.zig");
const usage = @import("../../usage/usage.zig");
const local_time = @import("../shared/local_time.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const display_width = @import("../shared/display_width.zig");
const types = @import("../shared/types.zig");
const update_notes = @import("../upgrade/update_notes.zig");
const update_target = @import("../upgrade/update_target.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const folder_trust = @import("../hooks_host/hooks_host.zig").folder_trust;

const Allocator = std.mem.Allocator;

fn providerDisplayName(provider: *const model_provider.ProviderId) []const u8 {
    return if (provider.* == .configured) provider.label() else provider_catalog.label(provider.*);
}

fn permissionModeLabel(mode: types.PermissionMode) []const u8 {
    return permissions.permissionModeLabel(mode);
}

pub const OutputFormat = enum {
    text,
    json,
};

const OmitStr = struct { v: ?[]const u8 };
const EmptyNullStr = struct { v: []const u8 };
const RawJson = struct { v: ?[]const u8 };
const OptU64Null = struct { v: ?u64 };
const OptU64Omit = struct { v: ?u64 };
const OptI64Null = struct { v: ?i64 };
const NzU64 = struct { v: u64 };
const TrueOnly = struct { v: bool };
const SecondsMs = struct { v: u32 };
const SafeStr = struct { v: []const u8 };
const OmitSafeStr = struct { v: ?[]const u8 };
const PathSafe = struct { v: []const u8 };

fn strVal(v: []const u8) []const u8 {
    return v;
}
fn optStr(v: ?[]const u8) ?[]const u8 {
    return v;
}
fn omitStr(v: ?[]const u8) OmitStr {
    return .{ .v = v };
}
fn emptyNullStr(v: []const u8) EmptyNullStr {
    return .{ .v = v };
}
fn rawJson(v: ?[]const u8) RawJson {
    return .{ .v = v };
}
fn u64Val(v: u64) u64 {
    return v;
}
fn optU64Null(v: ?u64) OptU64Null {
    return .{ .v = v };
}
fn optU64Omit(v: ?u64) OptU64Omit {
    return .{ .v = v };
}
fn optI64Null(v: ?i64) OptI64Null {
    return .{ .v = v };
}
fn nzU64(v: u64) NzU64 {
    return .{ .v = v };
}
fn boolVal(v: bool) bool {
    return v;
}
fn trueOnly(v: bool) TrueOnly {
    return .{ .v = v };
}
fn secondsMs(v: u32) SecondsMs {
    return .{ .v = v };
}
fn safeStr(v: []const u8) SafeStr {
    return .{ .v = v };
}
fn omitSafeStr(v: ?[]const u8) OmitSafeStr {
    return .{ .v = v };
}
fn pathSafe(v: []const u8) PathSafe {
    return .{ .v = v };
}

noinline fn writeDecU64(w: *std.Io.Writer, value: u64) !void {
    var buf: [24]u8 = undefined;
    var n = value;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    try w.writeAll(buf[i..]);
}

noinline fn writeDecI64(w: *std.Io.Writer, value: i64) !void {
    if (value < 0) {
        try w.writeByte('-');
        try writeDecU64(w, @as(u64, @intCast(-@as(i128, value))));
        return;
    }
    try writeDecU64(w, @intCast(value));
}

noinline fn writeBool(w: *std.Io.Writer, value: bool) !void {
    try w.writeAll(if (value) "true" else "false");
}

noinline fn writeSafe(w: *std.Io.Writer, value: []const u8) !void {
    try w.print("{f}", .{text_utils.terminalSafe(value)});
}

noinline fn writeJsonStr(w: *std.Io.Writer, value: []const u8, stringify: bool) !void {
    if (stringify) {
        var jw: std.json.Stringify = .{ .writer = w };
        try jw.write(value);
        return;
    }
    try text_utils.writeJsonCompact(value, w);
}

noinline fn writeStrArrayJson(w: *std.Io.Writer, items: []const []const u8, stringify: bool) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonStr(w, item, stringify);
    }
    try w.writeByte(']');
}

const FieldKind = enum(u8) {
    str,
    opt_str_null,
    omit_str,
    empty_null_str,
    raw_json,
    json_val,
    u8,
    u16,
    u32,
    u64,
    i64,
    f64,
    opt_u64_null,
    opt_u64_omit,
    opt_i64_null,
    nz_u64,
    boolean,
    true_only,
    seconds_ms,
    str_list,
    opt_str_list_null,
    safe_str,
    omit_safe_str,
    path_safe,
};

fn fieldKindFor(comptime T: type) FieldKind {
    return switch (T) {
        []const u8, []u8, [:0]const u8 => .str,
        ?[]const u8, ?[]u8, ?[:0]const u8 => .opt_str_null,
        OmitStr => .omit_str,
        EmptyNullStr => .empty_null_str,
        RawJson => .raw_json,
        std.json.Value => .json_val,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        usize => if (@sizeOf(usize) == 8) .u64 else .u32,
        i64 => .i64,
        f64 => .f64,
        OptU64Null => .opt_u64_null,
        OptU64Omit => .opt_u64_omit,
        OptI64Null => .opt_i64_null,
        NzU64 => .nz_u64,
        bool => .boolean,
        TrueOnly => .true_only,
        SecondsMs => .seconds_ms,
        []const []const u8 => .str_list,
        ?[]const []const u8 => .opt_str_list_null,
        SafeStr => .safe_str,
        OmitSafeStr => .omit_safe_str,
        PathSafe => .path_safe,
        else => @compileError("unsupported output_contracts field type: " ++ @typeName(T)),
    };
}

fn fieldStream(comptime Row: type) []const u8 {
    const info = @typeInfo(Row).@"struct";
    comptime var total: usize = 0;
    inline for (info.field_names) |fname| total += 4 + fname.len;
    comptime var out: [total]u8 = undefined;
    comptime var pos: usize = 0;
    inline for (info.field_names, info.field_types) |fname, ftype| {
        const off: u16 = @intCast(@offsetOf(Row, fname));
        out[pos] = @backingInt(fieldKindFor(ftype));
        out[pos + 1] = @truncate(off);
        out[pos + 2] = @truncate(off >> 8);
        out[pos + 3] = @intCast(fname.len);
        @memcpy(out[pos + 4 ..][0..fname.len], fname);
        pos += 4 + fname.len;
    }
    const final = out;
    return &final;
}

const JsonOut = struct {
    w: *std.Io.Writer,
    first: bool = true,
    stringify_strings: bool = false,

    noinline fn key(self: *JsonOut, name: []const u8) !void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try self.w.writeByte('"');
        try self.w.writeAll(name);
        try self.w.writeAll("\":");
    }

    noinline fn beginObj(self: *JsonOut) !void {
        try self.w.writeByte('{');
        self.first = true;
    }

    noinline fn endObj(self: *JsonOut) !void {
        try self.w.writeByte('}');
        self.first = false;
    }

    noinline fn beginArrayField(self: *JsonOut, name: []const u8) !void {
        try self.key(name);
        try self.w.writeByte('[');
    }

    noinline fn endArray(self: *JsonOut) !void {
        try self.w.writeByte(']');
        self.first = false;
    }

    noinline fn emit(self: *JsonOut, stream: []const u8, base: [*]const u8) !void {
        var pos: usize = 0;
        while (pos < stream.len) {
            const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
            const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
            const nlen: usize = stream[pos + 3];
            const n = stream[pos + 4 ..][0..nlen];
            pos += 4 + nlen;
            const p = base + off;
            switch (kind) {
                .str => {
                    try self.key(n);
                    try writeJsonStr(self.w, @as(*align(1) const []const u8, @ptrCast(p)).*, self.stringify_strings);
                },
                .opt_str_null => {
                    try self.key(n);
                    if (@as(*align(1) const ?[]const u8, @ptrCast(p)).*) |v|
                        try writeJsonStr(self.w, v, self.stringify_strings)
                    else
                        try self.w.writeAll("null");
                },
                .omit_str => if (@as(*align(1) const OmitStr, @ptrCast(p)).v) |v| {
                    try self.key(n);
                    try writeJsonStr(self.w, v, self.stringify_strings);
                },
                .empty_null_str => {
                    try self.key(n);
                    const v = @as(*align(1) const EmptyNullStr, @ptrCast(p)).v;
                    if (v.len == 0) try self.w.writeAll("null") else try writeJsonStr(self.w, v, self.stringify_strings);
                },
                .raw_json => {
                    try self.key(n);
                    if (@as(*align(1) const RawJson, @ptrCast(p)).v) |v| try self.w.writeAll(v) else try self.w.writeAll("null");
                },
                .json_val => {
                    try self.key(n);
                    try text_utils.writeJsonCompact(@as(*align(1) const std.json.Value, @ptrCast(p)).*, self.w);
                },
                .u8 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u8, @ptrCast(p)).*);
                },
                .u16 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u16, @ptrCast(p)).*);
                },
                .u32 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u32, @ptrCast(p)).*);
                },
                .u64 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u64, @ptrCast(p)).*);
                },
                .i64 => {
                    try self.key(n);
                    try writeDecI64(self.w, @as(*align(1) const i64, @ptrCast(p)).*);
                },
                .f64 => {
                    try self.key(n);
                    try self.w.print("{d}", .{@as(*align(1) const f64, @ptrCast(p)).*});
                },
                .opt_u64_null => {
                    try self.key(n);
                    if (@as(*align(1) const OptU64Null, @ptrCast(p)).v) |v| try writeDecU64(self.w, v) else try self.w.writeAll("null");
                },
                .opt_u64_omit => if (@as(*align(1) const OptU64Omit, @ptrCast(p)).v) |v| {
                    try self.key(n);
                    try writeDecU64(self.w, v);
                },
                .opt_i64_null => {
                    try self.key(n);
                    if (@as(*align(1) const OptI64Null, @ptrCast(p)).v) |v| try writeDecI64(self.w, v) else try self.w.writeAll("null");
                },
                .nz_u64 => {
                    const v = @as(*align(1) const NzU64, @ptrCast(p)).v;
                    if (v != 0) {
                        try self.key(n);
                        try writeDecU64(self.w, v);
                    }
                },
                .boolean => {
                    try self.key(n);
                    try writeBool(self.w, @as(*align(1) const bool, @ptrCast(p)).*);
                },
                .true_only => if (@as(*align(1) const TrueOnly, @ptrCast(p)).v) {
                    try self.key(n);
                    try self.w.writeAll("true");
                },
                .seconds_ms => {
                    try self.key(n);
                    try writeSeconds(self.w, @as(*align(1) const SecondsMs, @ptrCast(p)).v);
                },
                .str_list => {
                    try self.key(n);
                    try writeStrArrayJson(self.w, @as(*align(1) const []const []const u8, @ptrCast(p)).*, self.stringify_strings);
                },
                .opt_str_list_null => {
                    try self.key(n);
                    if (@as(*align(1) const ?[]const []const u8, @ptrCast(p)).*) |items|
                        try writeStrArrayJson(self.w, items, self.stringify_strings)
                    else
                        try self.w.writeAll("null");
                },
                .safe_str, .omit_safe_str, .path_safe => unreachable,
            }
        }
    }

    noinline fn emitObj(self: *JsonOut, stream: []const u8, base: [*]const u8) !void {
        try self.beginObj();
        try self.emit(stream, base);
        try self.endObj();
    }

    inline fn fields(self: *JsonOut, row: anytype) !void {
        return self.emit(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn obj(self: *JsonOut, row: anytype) !void {
        return self.emitObj(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }
};

noinline fn emitKv(w: *std.Io.Writer, alloc: Allocator, prefix: []const u8, sep: []const u8, stream: []const u8, base: [*]const u8) !void {
    var pos: usize = 0;
    while (pos < stream.len) {
        const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
        const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
        const nlen: usize = stream[pos + 3];
        const n = stream[pos + 4 ..][0..nlen];
        pos += 4 + nlen;
        const p = base + off;
        switch (kind) {
            .str => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll(@as(*align(1) const []const u8, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .safe_str => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafe(w, @as(*align(1) const SafeStr, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            .omit_str => if (@as(*align(1) const OmitStr, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll(v);
                try w.writeByte('\n');
            },
            .omit_safe_str => if (@as(*align(1) const OmitSafeStr, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafe(w, v);
                try w.writeByte('\n');
            },
            .path_safe => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafePath(alloc, w, @as(*align(1) const PathSafe, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            .u64 => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecU64(w, @as(*align(1) const u64, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .i64 => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecI64(w, @as(*align(1) const i64, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .opt_u64_omit => if (@as(*align(1) const OptU64Omit, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecU64(w, v);
                try w.writeByte('\n');
            },
            .boolean => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeBool(w, @as(*align(1) const bool, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .true_only => if (@as(*align(1) const TrueOnly, @ptrCast(p)).v) {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll("true\n");
            },
            .seconds_ms => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSeconds(w, @as(*align(1) const SecondsMs, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            else => unreachable,
        }
    }
}

inline fn writeKv(w: *std.Io.Writer, alloc: Allocator, prefix: []const u8, sep: []const u8, row: anytype) !void {
    return emitKv(w, alloc, prefix, sep, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
}

/// Process exit status when the command line itself is wrong: an unknown
/// command, an unknown or invalid flag, or a missing or bad argument. Work
/// that fails after the command line is accepted exits 1.
pub const usage_exit_code: u8 = 2;

/// Whether a hook runs. `trusted` runs, `waiting` needs the person's trust (of its folder, or of their own file),
/// `changed` comes from a hook file whose hooks changed since the person trusted them, so it does not run until they
/// trust it again, and `disabled` is switched off by the person. The JSON names stay as they are (R5.2); text says
/// `runs`, `waits for trust`, `changed`, and `disabled`.
pub const HookStatus = enum { trusted, waiting, changed, disabled };

/// One hook as `fx hook list` and `fx hook show` report it.
pub const HookRow = struct {
    id: []const u8,
    event: []const u8,
    /// Null when the hook has no matcher.
    matcher: ?[]const u8,
    /// The shell text, or the argv items joined by spaces.
    command: []const u8,
    layer: []const u8,
    /// The file the hook came from, as fx read it.
    file: []const u8,
    status: HookStatus,
};

/// A problem fx found while it read a hook file.
pub const HookProblem = struct {
    file: []const u8,
    where: []const u8,
    message: []const u8,
};

/// `fx hook list`, as text or JSON. Both formats come from this one snapshot.
pub const HookListSnapshot = struct {
    enabled: bool,
    workspace: []const u8,
    trust_refused: bool,
    hooks: []const HookRow = &.{},
    problems: []const HookProblem = &.{},
    /// The hook files fx reads. Text lists them when there are no hooks; JSON leaves them out.
    checked_files: []const []const u8 = &.{},

    pub fn render(self: HookListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_list"),
            .enabled = self.enabled,
            .workspace = self.workspace,
            .trust_refused = self.trust_refused,
        });
        try j.beginArrayField("hooks");
        for (self.hooks, 0..) |hook, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try writeHookRowFields(&j, hook);
            try j.endObj();
        }
        try j.endArray();
        try j.beginArrayField("problems");
        for (self.problems, 0..) |problem, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .file = problem.file,
                .where = problem.where,
                .message = problem.message,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookListSnapshot, alloc: Allocator) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll("Hooks for ");
        try writeSafe(w, self.workspace);
        if (!self.enabled) try w.writeAll(" (experimental.hooks is off: no hook runs)");
        try w.writeByte('\n');
        if (self.hooks.len == 0) {
            try w.writeAll("No hooks for this workspace.\nfx reads hook files from:\n");
            for (self.checked_files) |file| {
                try w.writeAll("  ");
                try writeSafePath(alloc, w, file);
                try w.writeByte('\n');
            }
        } else {
            try writeHookTable(arena_state.allocator(), w, self.hooks);
            try w.writeByte('\n');
            try writeHookSummary(w, self.hooks, self.trust_refused);
        }
        if (self.trust_refused) try w.writeAll("\nThe trust file was refused, so no hook runs. See the problems below.\n");
        if (self.problems.len > 0) {
            try w.writeAll("\nProblems:\n");
            for (self.problems) |problem| {
                try w.writeAll("  ");
                try writeSafePath(alloc, w, problem.file);
                if (problem.where.len > 0) {
                    try w.writeAll(" (");
                    try writeSafe(w, problem.where);
                    try w.writeByte(')');
                }
                try w.writeAll(": ");
                try writeSafe(w, problem.message);
                try w.writeByte('\n');
            }
        }
        return try out.toOwnedSlice();
    }
};

/// `fx hook show ID`, as text or JSON.
pub const HookShowSnapshot = struct {
    hook: HookRow,
    /// The only hook type fx runs today.
    hook_type: []const u8 = "command",
    timeout_ms: u32,
    on_failure: []const u8,

    pub fn render(self: HookShowSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("hook_show") });
        try j.key("hook");
        try j.beginObj();
        try writeHookRowFields(&j, self.hook);
        // Trust no longer covers the files a command names, so these fields are always empty. They stay because
        // `--json` fields are only added (R5.2).
        try j.fields(.{
            .type = self.hook_type,
            .timeout_seconds = secondsMs(self.timeout_ms),
            .on_failure = self.on_failure,
            .named_files = rawJson("[]"),
            .named_files_dropped = u64Val(0),
        });
        try j.endObj();
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeKv(&out.writer, alloc, "", ": ", .{
            .id = safeStr(self.hook.id),
            .event = self.hook.event,
            .matcher = safeStr(self.hook.matcher orelse "none"),
            .command = safeStr(self.hook.command),
            .layer = self.hook.layer,
            .file = pathSafe(self.hook.file),
            .status = hookStatusText(self.hook),
            .type = self.hook_type,
            .timeout_seconds = secondsMs(self.timeout_ms),
            .on_failure = self.on_failure,
        });
        return try out.toOwnedSlice();
    }
};

/// One hook run, as `fx hook log` reads it from the run log.
pub const HookLogEntry = struct {
    time_ms: i64,
    event: []const u8,
    match: ?[]const u8,
    surface: []const u8,
    session_id: ?[]const u8,
    ran: usize,
    decision: []const u8,
    decided_by: ?[]const u8,
    reason: ?[]const u8,
    notices: usize,
    changed: []const []const u8 = &.{},
};

/// `fx hook log`: the most recent hook runs, oldest first. Text and JSON come from this one snapshot.
pub const HookLogSnapshot = struct {
    /// The current run log, as fx reads it.
    file: []const u8,
    entries: []const HookLogEntry = &.{},
    /// Lines in the shown range that did not parse. They are counted, not shown.
    skipped_lines: usize = 0,

    pub fn render(self: HookLogSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookLogSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("hook_log"), .file = self.file });
        try j.beginArrayField("entries");
        for (self.entries, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(entry);
        }
        try j.endArray();
        try j.fields(.{ .skipped_lines = self.skipped_lines });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookLogSnapshot, alloc: Allocator) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.entries.len == 0) {
            try w.writeAll("No hook has run yet.\nLog: ");
            try writeSafePath(alloc, w, self.file);
            try w.writeByte('\n');
        } else {
            try writeHookLogTable(arena_state.allocator(), w, self.entries);
        }
        if (self.skipped_lines > 0) {
            try writeDecU64(w, self.skipped_lines);
            try w.writeAll(if (self.skipped_lines == 1) " line could not be read.\n" else " lines could not be read.\n");
        }
        return try out.toOwnedSlice();
    }
};

/// The table `fx hook log` prints: TIME, EVENT, MATCH, RAN, DECISION, BY. A reason goes on the line after its row.
fn writeHookLogTable(arena: Allocator, w: *std.Io.Writer, entries: []const HookLogEntry) !void {
    const header = [_][]const u8{ "TIME", "EVENT", "MATCH", "RAN", "DECISION", "BY" };
    const cells = try arena.alloc([6][]const u8, entries.len + 1);
    cells[0] = header;
    for (entries, 1..) |entry, row| {
        var time_buf: [19]u8 = undefined;
        cells[row] = .{
            try arena.dupe(u8, formatLogTime(&time_buf, entry.time_ms)),
            try safeCell(arena, entry.event),
            try safeCell(arena, entry.match orelse "-"),
            try arena.print("{d}", .{entry.ran}),
            try safeCell(arena, entry.decision),
            try safeCell(arena, entry.decided_by orelse "-"),
        };
    }
    var widths: [6]usize = @splat(0);
    for (cells) |row| for (row, 0..) |cell, column| {
        widths[column] = @max(widths[column], cell.len);
    };
    for (cells, 0..) |row, index| {
        for (row, 0..) |cell, column| {
            try w.writeAll(cell);
            if (column + 1 == row.len) break;
            for (0..widths[column] - cell.len + 2) |_| try w.writeByte(' ');
        }
        try w.writeByte('\n');
        if (index > 0) {
            if (entries[index - 1].reason) |reason| try w.print("  reason: {f}\n", .{text_utils.terminalSafe(reason)});
        }
    }
}

/// `2023-11-14 17:13:20` in local time, or `unknown` outside the supported range.
fn formatLogTime(buf: *[19]u8, ms: i64) []const u8 {
    const reading = local_time.local(ms) orelse return "unknown";
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        reading.year,
        reading.month.numeric(),
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch "unknown";
}

/// One notice a hook left during `fx hook test`.
pub const HookNoticeRow = struct {
    kind: []const u8,
    hook_id: []const u8,
    text: []const u8,
};

/// `fx hook test EVENT`: the answer the matching hooks gave, merged the way fx merges it. Text and JSON come from this one snapshot.
pub const HookTestSnapshot = struct {
    event: []const u8,
    /// The value the hooks matched on, when the person gave one.
    match: ?[]const u8 = null,
    ran: usize,
    trust_refused: bool,
    /// Set when the trust file uses a schema version newer than this build writes (opened read-only).
    trust_newer_version: bool = false,
    /// Matching hooks that waited for trust and did not run, because fx's own agent runs only trusted hooks.
    skipped_waiting: usize = 0,
    /// Matching hooks whose hook file changed and that did not run, because fx's own agent runs only trusted hooks.
    skipped_changed: usize = 0,
    /// Untrusted or changed matching hooks that ran when a person invoked `fx hook test`.
    untrusted_or_changed_ran: []const []const u8 = &.{},
    decision: []const u8,
    reason: ?[]const u8 = null,
    decided_by: ?[]const u8 = null,
    updated_input: ?[]const u8 = null,
    /// True when `updated_input` is raw JSON, as a PreToolUse answer carries it. Otherwise JSON writes it as a string.
    updated_input_is_json: bool = false,
    additional_context: ?[]const u8 = null,
    continue_reason: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
    /// Always a JSON string: a PostToolUse answer may be plain text or JSON.
    updated_output: ?[]const u8 = null,
    retry: bool = false,
    notices: []const HookNoticeRow = &.{},

    pub fn render(self: HookTestSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookTestSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_test"),
            .event = self.event,
            .ran = self.ran,
            .decision = self.decision,
            .reason = self.reason,
            .decided_by = self.decided_by,
        });
        try j.key("updated_input");
        if (self.updated_input) |text| {
            if (self.updated_input_is_json) try j.w.writeAll(text) else try text_utils.writeJsonCompact(text, j.w);
        } else {
            try j.w.writeAll("null");
        }
        try j.fields(.{
            .additional_context = self.additional_context,
            .continue_reason = self.continue_reason,
            .stop_reason = self.stop_reason,
            .updated_output = self.updated_output,
            .retry = self.retry,
        });
        try j.beginArrayField("notices");
        for (self.notices, 0..) |notice, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(notice);
        }
        try j.endArray();
        try j.fields(.{
            .trust_refused = self.trust_refused,
            .trust_newer_version = self.trust_newer_version,
            .skipped_waiting = self.skipped_waiting,
            .skipped_changed = self.skipped_changed,
            .untrusted_or_changed_ran = self.untrusted_or_changed_ran,
        });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookTestSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.trust_refused) {
            try w.writeAll("The trust file was refused, so no hook runs.\n");
            return try out.toOwnedSlice();
        }
        if (self.trust_newer_version) {
            try w.writeAll("The trust file was written by a newer version of fx and is opened read-only, so no hook runs.\n");
            return try out.toOwnedSlice();
        }
        if (self.ran == 0) {
            try w.writeAll("No hook matched ");
            try w.writeAll(self.event);
            if (self.match) |value| {
                try w.writeAll(" for \"");
                try writeSafe(w, value);
                try w.writeByte('"');
            }
            try w.writeAll(".\n");
            try writeSkippedWaiting(w, self.skipped_waiting);
            try writeSkippedChanged(w, self.skipped_changed);
            return try out.toOwnedSlice();
        }
        try w.writeAll("Ran ");
        try writeDecU64(w, self.ran);
        try w.writeAll(if (self.ran == 1) " hook for " else " hooks for ");
        try w.writeAll(self.event);
        try w.writeAll(".\n");
        try writeSkippedWaiting(w, self.skipped_waiting);
        try writeSkippedChanged(w, self.skipped_changed);
        try writeKv(w, alloc, "", ": ", .{
            .decision = self.decision,
            .reason = omitSafeStr(self.reason),
            .decided_by = omitSafeStr(self.decided_by),
            .updated_input = omitSafeStr(self.updated_input),
            .additional_context = omitSafeStr(self.additional_context),
            .continue_reason = omitSafeStr(self.continue_reason),
            .stop_reason = omitSafeStr(self.stop_reason),
            .updated_output = omitSafeStr(self.updated_output),
            .retry = trueOnly(self.retry),
        });
        for (self.notices) |notice| {
            try w.writeAll("notice: ");
            try w.writeAll(notice.kind);
            try w.writeAll(" from ");
            try writeSafe(w, notice.hook_id);
            try w.writeAll(": ");
            try writeSafe(w, notice.text);
            try w.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }
};

/// Says how many matching hooks fx's own agent skipped because they wait for trust. Writes nothing for zero.
noinline fn writeSkippedWaiting(writer: *std.Io.Writer, count: usize) !void {
    if (count == 0) return;
    try writer.writeAll("Skipped ");
    try writeDecU64(writer, count);
    try writer.writeAll(if (count == 1) " waiting hook: fx's own agent runs only trusted hooks.\n" else " waiting hooks: fx's own agent runs only trusted hooks.\n");
}

/// Says how many matching hooks fx's own agent skipped because their hook file changed. Writes nothing for zero.
noinline fn writeSkippedChanged(writer: *std.Io.Writer, count: usize) !void {
    if (count == 0) return;
    try writer.writeAll("Skipped ");
    try writeDecU64(writer, count);
    try writer.writeAll(if (count == 1) " changed hook: fx's own agent runs only trusted hooks.\n" else " changed hooks: fx's own agent runs only trusted hooks.\n");
}

/// `fx hook trust`: the folder, each hook file this call turned on with its hooks, and the trust file.
/// Hooks-only; `.mcp.json` server approval is owned by `fx mcp approve` and `/trust`.
pub const HookTrustSnapshot = struct {
    trusted: []const []const u8,
    /// The trust file, as fx reads and writes it.
    file: []const u8,
    folder: []const u8,
    files: []const folder_trust.ListedFile = &.{},
    /// Kept for additive JSON compatibility; `fx hook trust` is hooks-only, so this is always false.
    mcp: bool = false,
    /// Whether `hooks-trust.json` was actually written by this call.
    saved: bool = true,
    /// Text-only: whether to include the hook listing here. False when the caller printed it before `apply()`.
    include_listing: bool = true,

    pub fn render(self: HookTrustSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookTrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_trust"),
            .trusted = self.trusted,
            .file = self.file,
            .folder = self.folder,
        });
        try j.beginArrayField("files");
        for (self.files, 0..) |file, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.fields(.{ .path = file.hook_file.path });
            try j.beginArrayField("hooks");
            for (file.hooks, 0..) |hook, hook_index| {
                if (hook_index > 0) try j.w.writeByte(',');
                try j.obj(.{
                    .id = hook.id,
                    .event = hook.event,
                    .matcher = emptyNullStr(hook.matcher),
                    .command = hook.command,
                });
            }
            try j.endArray();
            try j.endObj();
        }
        try j.endArray();
        try j.fields(.{ .mcp = self.mcp, .saved = self.saved });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookTrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.files.len == 0) {
            try w.writeAll("No hooks in this folder wait for trust: ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeByte('\n');
            if (self.saved) {
                try w.writeAll("Saved to ");
                try writeSafePath(alloc, w, self.file);
                try w.writeAll(".\n");
            }
            return try out.toOwnedSlice();
        }
        if (!self.saved) {
            try w.writeAll("No changes saved for this folder: ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeAll(".\n");
            return try out.toOwnedSlice();
        }
        try w.writeAll("Trusted this folder: ");
        try writeSafePath(alloc, w, self.folder);
        try w.writeByte('\n');
        if (self.include_listing) try folder_trust.writeListing(w, self.files);
        try w.writeAll("Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

/// `fx hook untrust`: whether this call took back the folder's hook trust, and the trust file.
/// Hooks-only; `.mcp.json` server approval is owned by `fx mcp approve` and `/trust`.
pub const HookUntrustSnapshot = struct {
    folder: []const u8,
    removed: bool,
    /// Kept for additive JSON compatibility; `fx hook untrust` is hooks-only, so this is always false.
    mcp: bool = false,
    /// The trust file, as fx reads and writes it.
    file: []const u8,

    pub fn render(self: HookUntrustSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookUntrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = strVal("hook_untrust"),
            .folder = self.folder,
            .removed = self.removed,
            .mcp = self.mcp,
            .file = self.file,
        });
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookUntrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (!self.removed) {
            try w.writeAll("This folder was not trusted: ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeAll(".\n");
            return try out.toOwnedSlice();
        }
        try w.writeAll("Removed the trust of this folder: ");
        try writeSafePath(alloc, w, self.folder);
        try w.writeAll(". Its hooks wait for trust again. Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

/// `fx hook enable` and `fx hook disable`: the state one hook now has in this workspace.
pub const HookStateSnapshot = struct {
    id: []const u8,
    disabled: bool,
    /// The trust file, as fx reads and writes it.
    file: []const u8,

    pub fn render(self: HookStateSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookStateSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = strVal("hook_state"),
            .id = self.id,
            .disabled = self.disabled,
            .file = self.file,
        });
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookStateSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(if (self.disabled) "Disabled hook " else "Enabled hook ");
        try writeSafe(w, self.id);
        try w.writeAll(" for this workspace. Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

/// The fields a hook row shares between list and show, without the braces.
noinline fn writeHookRowFields(j: *JsonOut, hook: HookRow) !void {
    try j.fields(.{
        .id = hook.id,
        .event = hook.event,
        .matcher = hook.matcher,
        .command = hook.command,
        .layer = hook.layer,
        .file = hook.file,
        .status = @tagName(hook.status),
    });
}

/// The status a person reads.
fn hookStatusText(hook: HookRow) []const u8 {
    return switch (hook.status) {
        .trusted => "runs",
        .waiting => "waits for trust",
        .changed => "changed",
        .disabled => "disabled",
    };
}

/// The table `fx hook list` prints: ID, EVENT, MATCHER, STATUS, FILE. The last column is not padded.
fn writeHookTable(arena: Allocator, w: *std.Io.Writer, hooks: []const HookRow) !void {
    const header = [_][]const u8{ "ID", "EVENT", "MATCHER", "STATUS", "FILE" };
    const cells = try arena.alloc([5][]const u8, hooks.len + 1);
    cells[0] = header;
    for (hooks, 1..) |hook, row| {
        cells[row] = .{
            try safeCell(arena, hook.id),
            hook.event,
            try safeCell(arena, hook.matcher orelse "-"),
            hookStatusText(hook),
            try safeCell(arena, try displayPath(arena, hook.file)),
        };
    }
    var widths: [5]usize = @splat(0);
    for (cells) |row| for (row, 0..) |cell, column| {
        widths[column] = @max(widths[column], cell.len);
    };
    for (cells) |row| {
        for (row, 0..) |cell, column| {
            try w.writeAll(cell);
            if (column + 1 == row.len) break;
            for (0..widths[column] - cell.len + 2) |_| try w.writeByte(' ');
        }
        try w.writeByte('\n');
    }
}

fn writeHookSummary(w: *std.Io.Writer, hooks: []const HookRow, trust_refused: bool) !void {
    var trusted: usize = 0;
    var waiting: usize = 0;
    var changed: usize = 0;
    var disabled: usize = 0;
    for (hooks) |hook| switch (hook.status) {
        .trusted => trusted += 1,
        .waiting => waiting += 1,
        .changed => changed += 1,
        .disabled => disabled += 1,
    };
    try writeDecU64(w, hooks.len);
    try w.writeAll(if (hooks.len == 1) " hook: " else " hooks: ");
    try writeDecU64(w, trusted);
    try w.writeAll(" running, ");
    try writeDecU64(w, waiting);
    try w.writeAll(" waiting for trust");
    if (changed > 0) {
        try w.writeAll(", ");
        try writeDecU64(w, changed);
        try w.writeAll(" changed");
    }
    if (disabled > 0) {
        try w.writeAll(", ");
        try writeDecU64(w, disabled);
        try w.writeAll(" disabled");
    }
    try w.writeByte('.');
    // One trust step turns on every hook that waits or changed. The hint is left out when the trust file is refused,
    // since the trust command would refuse too.
    if (!trust_refused and (waiting > 0 or changed > 0)) try w.writeAll(" Run fx hook trust to trust them.");
    try w.writeByte('\n');
}

/// A path as the person sees it: `~/.fx` when the profile is the default one.
fn displayPath(arena: Allocator, path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try profile_paths.writeDisplayText(&out.writer, path);
    return try out.toOwnedSlice();
}

/// `text` as a table cell, in arena memory, with control bytes escaped. The table measures the cell,
/// so the width it pads to is the width the terminal shows.
fn safeCell(arena: Allocator, text: []const u8) ![]u8 {
    return arena.print("{f}", .{text_utils.terminalSafe(text)});
}

/// Writes a path the way a person reads it, with control bytes escaped.
noinline fn writeSafePath(alloc: Allocator, writer: *std.Io.Writer, path: []const u8) !void {
    var display: std.Io.Writer.Allocating = .init(alloc);
    defer display.deinit();
    try profile_paths.writeDisplayText(&display.writer, path);
    try writeSafe(writer, display.written());
}

/// Writes a timeout in seconds without rounding: 60000 is `60`, 1500 is `1.5`.
noinline fn writeSeconds(writer: *std.Io.Writer, ms: u32) std.Io.Writer.Error!void {
    try writeDecU64(writer, ms / 1000);
    const fraction = ms % 1000;
    if (fraction == 0) return;
    var digits: [3]u8 = .{
        '0' + @as(u8, @intCast(fraction / 100)),
        '0' + @as(u8, @intCast(fraction / 10 % 10)),
        '0' + @as(u8, @intCast(fraction % 10)),
    };
    var len: usize = digits.len;
    while (digits[len - 1] == '0') len -= 1;
    try writer.writeByte('.');
    try writer.writeAll(digits[0..len]);
}

/// Process exit status for a command whose terminal hung up: 128 + SIGHUP, the
/// status a shell reports for a process SIGHUP ended. WASI has no signals, so 1.
pub const terminal_hung_up_exit_code: u8 = if (host_target.is_wasm)
    1
else
    128 + @as(u8, @intCast(@backingInt(std.posix.SIG.HUP)));

pub const CommandFailureSnapshot = struct {
    kind: []const u8,
    message: []const u8,
    code: []const u8,

    pub fn renderJson(self: CommandFailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = self.kind,
            .@"error" = self.message,
            .code = self.code,
        });
        return try out.toOwnedSlice();
    }
};

pub const UsageSnapshot = struct {
    snapshot: *const usage.Snapshot,
    /// The period the totals and model rows cover.
    period: usage.Period = .month,

    pub fn render(
        self: UsageSnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        if (s.scope == .codex) return self.renderCodexText(alloc);
        if (s.scope == .grok) return self.renderGrokText(alloc);
        if (isGoogleUsage(s)) return self.renderGoogleText(alloc);
        const v = s.of(self.period);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        // The period stays in UTC days, the days AI Gateway reports by.
        try out.writer.print("Usage ({s}, UTC) from AI Gateway", .{v.period.label()});
        if (v.fetched_at_ms) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        if (s.token_pass) |shown| if (shown.usage) |pass| try writeTokenPassText(&out.writer, pass);
        switch (s.status) {
            .ready, .fetching => {},
            .failed => |f| try writeUsageFailure(&out.writer, f, "AI Gateway"),
            .unavailable => |u| try out.writer.print("{s}\n", .{switch (u) {
                .no_gateway_sign_in => "Usage needs an AI Gateway sign-in: run fx login or set an API key.",
                .no_team => "Usage needs a team: run fx login and pick one.",
                .unsupported_provider => "Usage isn't shown for this provider yet; it reads AI Gateway.",
                .refresh_needed, .google_refresh_needed => "The sign-in needs a refresh: send a message in fx, then run fx usage again.",
                .google_api_key => "A Gemini API key has no Google AI Ultra plan allowance. Sign in with Google: fx login google.",
            }}),
        }
        if (v.budget) |b| {
            try out.writer.print("Budget        ${d:.2} of ${d:.2}{s}\n", .{ b.spent, b.limit, switch (b.period) {
                .daily => " today",
                .weekly => " this week",
                .monthly => " this month",
                .none => "",
            } });
        }
        const t = v.totals;
        try out.writer.print("Spend         ${d:.4}\nRequests      {d}\n", .{ t.total_cost, t.request_count });
        try out.writer.print(
            "Tokens        {d} (input {d} · output {d} · cache read {d} · cache write {d} · reasoning {d})\n",
            .{ t.totalTokens(), t.input_tokens, t.output_tokens, t.cache_read_tokens, t.cache_write_tokens, t.reasoning_tokens },
        );
        if (v.models.len > 0) {
            try out.writer.writeAll("\nBy model\n");
            for (v.models) |model| {
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, model.model);
                try out.writer.print("  ${d:.4}  {d} requests  {d} tokens\n", .{
                    model.totals.total_cost,
                    model.totals.request_count,
                    model.totals.totalTokens(),
                });
            }
        }
        return try out.toOwnedSlice();
    }

    /// A ChatGPT plan through Codex: the plan, credits and each limit window.
    fn renderCodexText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        const profile: ?usage.codex.Profile = if (s.codex_usage) |u| u.profile else null;
        try out.writer.writeAll("Codex usage from ChatGPT");
        if (profile) |p| if (p.name) |name| {
            try out.writer.writeAll(" for ");
            try writeTerminalSafe(&out.writer, alloc, name);
        };
        if (s.fetchedAtMs()) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready => {},
            .fetching => if (s.codex_usage == null) try out.writer.writeAll("Fetching usage from ChatGPT.\n"),
            .failed => |f| try writeUsageFailure(&out.writer, f, "ChatGPT"),
            .unavailable => {},
        }
        const u = s.codex_usage orelse return try out.toOwnedSlice();
        if (profile) |p| try writeCodexProfileText(&out.writer, alloc, s, p);
        if (s.codexBreakdown() != null) try writeCodexSharesText(&out.writer, alloc, s, self.period);
        try out.writer.writeAll("Plan          ");
        try writeTerminalSafe(&out.writer, alloc, u.plan);
        try out.writer.writeAll("\nCredits       ");
        if (u.credits) |c| {
            if (c.unlimited) {
                try out.writer.writeAll("unlimited");
            } else if (c.balance) |b| {
                try writeTerminalSafe(&out.writer, alloc, b);
            } else {
                try out.writer.writeAll(if (c.has_credits) "yes" else "none");
            }
        } else try out.writer.writeAll("-");
        try out.writer.print("\nSpend limit   {s}\n", .{if (u.spend_limit_reached) "reached" else "not reached"});
        if (!u.hasWindows()) {
            try out.writer.writeAll("Limits        none on this plan\n");
            return try out.toOwnedSlice();
        }
        try out.writer.writeAll("\nLimits\n");
        for (u.limits) |limit| {
            for ([_]?usage.codex.Window{ limit.primary, limit.secondary }) |maybe| {
                const w = maybe orelse continue;
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, limit.name);
                try out.writer.print(" ({d}h window): {d:.0}% used", .{ @divFloor(w.window_seconds, 3600), w.used_percent });
                if (w.resets_at_ms) |at| try writeLocalClock(&out.writer, ", resets ", at);
                try out.writer.writeByte('\n');
            }
        }
        return try out.toOwnedSlice();
    }

    /// A Grok plan: its allowance this period, by product, and its credits.
    fn renderGrokText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("Grok usage from xAI");
        if (s.fetchedAtMs()) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready => {},
            .fetching => if (s.grok_usage == null) try out.writer.writeAll("Fetching usage from Grok.\n"),
            .failed => |f| try writeUsageFailure(&out.writer, f, "Grok"),
            .unavailable => {},
        }
        const u = s.grok_usage orelse return try out.toOwnedSlice();
        try out.writer.writeAll("Plan          ");
        if (u.plan()) |plan| try writeTerminalSafe(&out.writer, alloc, plan) else try out.writer.writeAll("-");
        try out.writer.writeByte('\n');
        if (u.settings) |settings| if (settings.usage_url) |url| {
            try out.writer.writeAll("Usage page    ");
            try writeTerminalSafe(&out.writer, alloc, url);
            try out.writer.writeAll(" (managed by your team)\n");
        };
        if (!u.hasBilling()) {
            try out.writer.writeAll("Billing       none reported for this plan\n");
            return try out.toOwnedSlice();
        }
        if (u.used_percent) |used| {
            try out.writer.print("Used          {d:.0}% of the {s} allowance", .{ @floor(used), if (u.period) |p| @tagName(p) else "plan's" });
            if (u.resets_at_ms) |at| {
                try out.writer.writeAll(", resets ");
                if (local_time.local(at)) |reading| {
                    var date_buf: [24]u8 = undefined;
                    try out.writer.print("{s} ", .{formatDate(&date_buf, &reading)});
                    try writeClock(&out.writer, &reading);
                } else try out.writer.writeAll("unknown");
            }
            try out.writer.writeByte('\n');
        }
        for (u.products, 0..) |product, i| {
            try out.writer.writeAll(if (i == 0) "By product    " else ", ");
            try writeTerminalSafe(&out.writer, alloc, product.name);
            try out.writer.print(" {d:.1}%", .{product.used_percent});
        }
        if (u.products.len > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll("Credits       ");
        if ((u.prepaid_cents orelse 1) == 0) try out.writer.writeAll("none") else try writeOptionalCents(&out.writer, u.prepaid_cents);
        try out.writer.writeAll("\nPay as you go ");
        const turned_off = if (u.settings) |settings| (if (settings.on_demand_enabled) |on| !on else false) else false;
        if (turned_off or (u.on_demand_cap_cents orelse 0) == 0) {
            try out.writer.writeAll("off");
        } else {
            try writeOptionalCents(&out.writer, u.on_demand_used_cents orelse 0);
            try out.writer.writeAll(" of ");
            try writeOptionalCents(&out.writer, u.on_demand_cap_cents);
            try out.writer.writeAll(" this month");
        }
        try out.writer.writeByte('\n');
        return try out.toOwnedSlice();
    }

    /// A Google AI Ultra plan: the monthly allowance and per-model usage shares.
    fn renderGoogleText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("Usage: Google AI Ultra plan");
        if (s.fetchedAtMs()) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready => {},
            .fetching => if (s.google_usage == null) try out.writer.writeAll("Fetching usage from Google.\n"),
            .failed => |f| try writeUsageFailure(&out.writer, f, "Google"),
            .unavailable => |u| try out.writer.print("{s}\n", .{switch (u) {
                .google_api_key => "A Gemini API key has no Google AI Ultra plan allowance. Sign in with Google: fx login google.",
                .google_refresh_needed, .refresh_needed => "The sign-in needs a refresh: send a message in fx, then run fx usage again.",
                else => "Google plan usage is unavailable.",
            }}),
        }
        const u = s.google_usage orelse return try out.toOwnedSlice();
        var used_buf: [16]u8 = undefined;
        var left_buf: [16]u8 = undefined;
        try out.writer.print("{s} used, {s} left this month", .{
            usage.google.formatPercent(&used_buf, u.used_percent),
            usage.google.formatPercent(&left_buf, u.remaining_percent),
        });
        if (u.resetsAtMs()) |at| {
            try out.writer.writeAll(", resets ");
            if (local_time.local(at)) |reading| {
                var date_buf: [24]u8 = undefined;
                try out.writer.print("{s} ", .{formatDate(&date_buf, &reading)});
                try writeClock(&out.writer, &reading);
            } else try out.writer.writeAll("unknown");
        }
        try out.writer.writeByte('\n');
        if (u.models.len > 0) {
            try out.writer.writeAll("Share of usage by model\n");
            for (u.models) |model| {
                var share_buf: [16]u8 = undefined;
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, model.model_id);
                try out.writer.print("  {s}\n", .{usage.google.formatPercent(&share_buf, model.used_percent)});
            }
        }
        return try out.toOwnedSlice();
    }

    fn isGoogleUsage(s: *const usage.Snapshot) bool {
        if (s.scope == .google) return true;
        return s.status == .unavailable and (s.status.unavailable == .google_api_key or s.status.unavailable == .google_refresh_needed);
    }

    pub fn renderJson(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        const v = s.of(self.period);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("usage"),
            .schema_version = u64Val(2),
            .source = strVal(if (isGoogleUsage(s))
                "google"
            else switch (s.scope orelse .member) {
                .codex => "chatgpt",
                .grok => "grok",
                .google => "google",
                .member, .api_key => "ai_gateway",
            }),
            .period = v.period.label(),
            .status = @tagName(s.status),
            .reason = optStr(switch (s.status) {
                .failed => |f| @tagName(f),
                .unavailable => |u| switch (u) {
                    .google_refresh_needed => "refresh_needed",
                    else => @tagName(u),
                },
                .ready, .fetching => null,
            }),
            .fetched_at_ms = optI64Null(s.fetchedAtMsFor(self.period)),
        });
        try j.key("budget");
        if (v.budget) |b| {
            try j.obj(.{
                .limit = b.limit,
                .spent = b.spent,
                .period = @tagName(b.period),
            });
        } else {
            try j.w.writeAll("null");
        }
        try j.key("totals");
        try writeUsageTotalsJson(&j, v.totals);
        try j.beginArrayField("models");
        for (v.models, 0..) |model, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.fields(.{ .model = model.model });
            try j.key("totals");
            try writeUsageTotalsJson(&j, model.totals);
            try j.endObj();
        }
        try j.endArray();
        try j.key("codex");
        try text_utils.writeJsonCompact(s.codex_usage, j.w);
        try j.key("grok");
        try text_utils.writeJsonCompact(s.grok_usage, j.w);
        try j.key("google");
        try text_utils.writeJsonCompact(s.google_usage, j.w);
        try j.key("token_pass");
        try writeTokenPassJson(&j, if (s.token_pass) |shown| shown.usage else null);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// The Token Pass lines of `fx usage`: the 5-hour window of the $5 plan,
/// while it shows, then the monthly credit.
fn writeTokenPassText(writer: *std.Io.Writer, pass: usage.token_pass.Usage) !void {
    if (pass.showsWindow()) {
        const window = pass.window.?;
        var used_buf: [16]u8 = undefined;
        try writer.print("Token Pass 5-hour limit: {s}, ", .{usage.token_pass.formatUsed(&used_buf, window)});
        if (window.resetsAtMs()) |at| {
            try writeLocalClock(writer, "resets ", at);
        } else try writer.writeAll(if (window.notStarted()) "starts with your next request" else "reset time unknown");
        try writer.writeByte('\n');
    }
    var left_buf: [96]u8 = undefined;
    try writer.print("Token Pass credit:       {s}, ", .{usage.token_pass.formatLeft(&left_buf, pass)});
    const reading = if (pass.resetsAtMs()) |at| local_time.local(at) else null;
    if (reading) |r| {
        var date_buf: [24]u8 = undefined;
        try writer.print("resets {s} ", .{formatDate(&date_buf, &r)});
        try writeClock(writer, &r);
    } else try writer.writeAll("reset time unknown");
    try writer.writeByte('\n');
}

/// `token_pass` of `fx usage --json`: null without a pass or an answer.
fn writeTokenPassJson(j: *JsonOut, shown: ?usage.token_pass.Usage) !void {
    const pass = shown orelse return j.w.writeAll("null");
    try j.beginObj();
    try j.fields(.{
        .granted = optStr(pass.granted),
        .remaining = optStr(pass.remaining),
        .resets_at = optStr(pass.resets_at),
    });
    try j.key("window");
    if (pass.window) |window| {
        try j.beginObj();
        try j.fields(.{
            .limit = optStr(window.limit),
            .used = optStr(window.used),
            .used_percent = optU64Null(if (window.usedPercent()) |percent| @as(u64, percent) else null),
            .started_at = optStr(window.started_at),
            .resets_at = optStr(window.resets_at),
        });
        try j.endObj();
    } else try j.w.writeAll("null");
    try j.endObj();
}

/// Tokens by period, then records, habits and the most used plugins and
/// skills. Missing numbers read `-`.
fn writeCodexProfileText(writer: *std.Io.Writer, alloc: Allocator, s: *const usage.Snapshot, p: usage.codex.Profile) !void {
    try writer.writeAll("Tokens        ");
    const periods = [_]struct { value: ?u64, label: []const u8 }{
        .{ .value = s.codexTokens(.today), .label = "today" },
        .{ .value = s.codexTokens(.days_7), .label = "7d" },
        .{ .value = s.codexTokens(.month), .label = "month" },
        .{ .value = p.lifetime_tokens, .label = "lifetime" },
    };
    for (periods, 0..) |period, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeOptionalCount(writer, period.value);
        try writer.print(" {s}", .{period.label});
    }
    try writer.writeAll("\nRecord        peak day ");
    try writeOptionalCount(writer, p.peak_day_tokens);
    try writer.writeAll(" tokens, longest chat ");
    if (p.longest_turn_seconds) |sec| try writer.print("{d}h {d}m", .{ sec / 3600, sec % 3600 / 60 }) else try writer.writeAll("-");
    try writer.writeAll(", streak ");
    try writeOptionalCount(writer, p.streak_days);
    try writer.writeAll(" days (best ");
    try writeOptionalCount(writer, p.best_streak_days);
    try writer.writeAll("), ");
    try writeOptionalCount(writer, p.chats);
    try writer.writeAll(" chats\nHabits        fast mode ");
    if (p.fast_mode_percent) |pct| try writer.print("{d:.0}%", .{pct}) else try writer.writeAll("-");
    try writer.writeAll(", reasoning ");
    if (p.reasoning) |r| try writeTerminalSafe(writer, alloc, r) else try writer.writeAll("-");
    if (p.reasoning_percent) |pct| try writer.print(" ({d:.0}%)", .{pct});
    try writer.writeByte('\n');
}

/// Each model's and surface's share of `period`, largest first.
fn writeCodexSharesText(writer: *std.Io.Writer, alloc: Allocator, s: *const usage.Snapshot, period: usage.Period) !void {
    var buf: [usage.codex.max_shares]usage.codex.Share = undefined;
    inline for (.{ "model", "surface" }) |what| {
        const shares = if (comptime std.mem.eql(u8, what, "model")) s.codexModelShares(period, &buf) else s.codexSurfaceShares(period, &buf);
        try writer.print("Share by {s} ({s}): ", .{ what, period.label() });
        if (shares.len == 0) try writer.writeAll("none");
        for (shares, 0..) |share, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeTerminalSafe(writer, alloc, share.name);
            if (share.speed.len > 0) {
                try writer.writeByte(' ');
                try writeTerminalSafe(writer, alloc, share.speed);
            }
            var share_buf: [8]u8 = undefined;
            try writer.print(" {s}", .{usage.codex.formatShare(&share_buf, share.percent)});
        }
        try writer.writeByte('\n');
    }
}

fn writeOptionalCount(writer: *std.Io.Writer, value: ?u64) !void {
    if (value) |v| try writer.print("{d}", .{v}) else try writer.writeAll("-");
}

/// `<prefix>08:14 PDT` for a timestamp in milliseconds, in local time.
fn writeLocalClock(writer: *std.Io.Writer, prefix: []const u8, ms: i64) !void {
    try writer.writeAll(prefix);
    const reading = local_time.local(ms) orelse return writer.writeAll("unknown");
    try writeClock(writer, &reading);
}

/// `08:14 PDT`.
fn writeClock(writer: *std.Io.Writer, reading: *const local_time.Reading) !void {
    try writer.print("{d:0>2}:{d:0>2} {s}", .{ reading.hour, reading.minute, reading.zoneName() });
}

/// `Oct 11, 2026`.
fn formatDate(buf: *[24]u8, reading: *const local_time.Reading) []const u8 {
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month = months[reading.month.numeric() - 1];
    return std.mem.print(buf, "{s} {d}, {d}", .{ month, reading.day, reading.year }) catch "Unknown";
}

/// `Refresh failed: <why>.`, naming the service the numbers come from.
fn writeUsageFailure(writer: *std.Io.Writer, failure: usage.Failure, service: []const u8) !void {
    try writer.writeAll("Refresh failed: ");
    switch (failure) {
        .network => try writer.print("couldn't reach {s}", .{service}),
        .refused => try writer.print("{s} refused this sign-in", .{service}),
        .not_available => try writer.writeAll(if (std.mem.eql(u8, service, "AI Gateway"))
            "usage reports aren't available for this team"
        else
            "usage isn't available for this plan"),
        .rate_limited => try writer.writeAll("rate limited, try again shortly"),
        .server => try writer.print("{s} error", .{service}),
        .bad_response => try writer.print("unexpected {s} response", .{service}),
        .cache => try writer.writeAll("couldn't save the usage cache"),
    }
    try writer.writeAll(".\n");
}

/// `$12.50` for an amount in US cents, or `-`.
fn writeOptionalCents(writer: *std.Io.Writer, value: ?i64) !void {
    const cents: u64 = @intCast(@max(value orelse return writer.writeAll("-"), 0));
    try writer.print("${d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

noinline fn writeUsageTotalsJson(j: *JsonOut, totals: usage.report.Totals) !void {
    try j.obj(.{
        .total_tokens = totals.totalTokens(),
        .input_tokens = totals.input_tokens,
        .output_tokens = totals.output_tokens,
        .cache_read_tokens = totals.cache_read_tokens,
        .cache_write_tokens = totals.cache_write_tokens,
        .reasoning_tokens = totals.reasoning_tokens,
        .request_count = totals.request_count,
        .spend = totals.total_cost,
    });
}

pub fn workspaceErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidWorkspaceArgs => null,
        error.InvalidPath => "path is invalid",
        error.PathNotFound => "directory does not exist",
        error.NotDirectory => "path is not a directory",
        error.UnknownAdditionalDirectory => "directory is not configured as an additional workspace",
        error.PrimaryDirectory => "the primary workspace cannot be added or removed",
        error.TooManyDirectories => "additional directory limit reached",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.SettingsStoreUnavailable => "settings are unavailable",
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => "settings path is unsafe",
        else => "workspace update failed",
    };
}

pub const ConfigUnknownSetting = struct {
    key: settings_keys.UnknownKey,
    /// Where the key is: `~/.fx/settings.json` or `.fx.json`.
    file: []const u8,
    suggestion: ?[]const u8 = null,
};

/// `fx config list` and `fx config get` in git's format: one `key=value`
/// per line, lowest precedence first, with the origin first and a tab when
/// asked.
pub const ConfigSnapshot = struct {
    entries: []const settings_entries.Entry,
    /// Keys fx doesn't know. The JSON form lists them; the text form leaves
    /// them to the warnings on stderr.
    unknown: []const ConfigUnknownSetting = &.{},
    workspace_root: []const u8,
    show_origin: bool = false,
    /// `fx config get` of one plain key prints the value alone.
    value_only: bool = false,

    pub fn render(self: ConfigSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: ConfigSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (self.entries) |entry| {
            if (self.show_origin) {
                switch (entry.origin) {
                    .project => try out.writer.writeAll("file:.fx.json"),
                    .global => try out.writer.writeAll(profile_paths.displayText("file:~/.fx/settings.json")),
                    .workspace => {
                        try out.writer.writeAll("workspace:");
                        try writeTerminalSafe(&out.writer, alloc, self.workspace_root);
                    },
                    .env => try out.writer.print("env:{s}", .{entry.variable.?}),
                    .default => try out.writer.writeAll("default"),
                }
                try out.writer.writeByte('\t');
            }
            if (!self.value_only) {
                try writeTerminalSafe(&out.writer, alloc, entry.key);
                try out.writer.writeByte('=');
            }
            try writeConfigValue(&out.writer, alloc, entry.value);
            try out.writer.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    fn renderJson(self: ConfigSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("config") });
        try j.beginArrayField("entries");
        for (self.entries, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .key = entry.key,
                .value = entry.value,
                .origin = @tagName(entry.origin),
                .variable = omitStr(if (entry.origin == .env) entry.variable.? else null),
                .file = omitStr(if (entry.origin != .env and entry.origin != .default)
                    (if (entry.origin == .project) ".fx.json" else profile_paths.displayText("~/.fx/settings.json"))
                else
                    null),
                .workspace = omitStr(if (entry.origin == .workspace) self.workspace_root else null),
            });
        }
        try j.endArray();
        try j.beginArrayField("unknown");
        for (self.unknown, 0..) |unknown, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.key("key");
            try j.w.writeByte('"');
            if (unknown.key.parent) |parent| {
                try std.json.Stringify.encodeJsonStringChars(parent, .{}, j.w);
                try j.w.writeByte('.');
            }
            try std.json.Stringify.encodeJsonStringChars(unknown.key.name, .{}, j.w);
            try j.w.writeByte('"');
            try j.fields(.{
                .file = unknown.file,
                .workspace = unknown.key.workspace,
                .suggestion = unknown.suggestion,
            });
            try j.endObj();
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// What `fx config set` or `fx config unset` did to the profile settings, as
/// one line naming the key, the value, and the file, like other setters.
pub const ConfigChangeSnapshot = struct {
    unset: bool,
    key: []const u8,
    /// The saved value; null for `unset`.
    value: ?std.json.Value = null,
    changed: bool,

    pub fn render(self: ConfigChangeSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        switch (format) {
            .text => {
                try writeTerminalSafe(&out.writer, alloc, self.key);
                if (self.unset) {
                    try out.writer.writeAll(if (self.changed) profile_paths.displayText(" removed from ~/.fx/settings.json.\n") else profile_paths.displayText(" isn't set in ~/.fx/settings.json.\n"));
                } else {
                    try out.writer.writeAll(if (self.changed) " set to " else " is already ");
                    try writeConfigValue(&out.writer, alloc, self.value orelse .null);
                    try out.writer.writeAll(if (self.changed) profile_paths.displayText(" in ~/.fx/settings.json.\n") else ".\n");
                }
            },
            .json => {
                var j: JsonOut = .{ .w = &out.writer };
                try j.obj(.{
                    .kind = strVal("config"),
                    .action = strVal(if (self.unset) "unset" else "set"),
                    .key = self.key,
                    .value = self.value orelse std.json.Value.null,
                    .changed = self.changed,
                    .file = strVal(profile_paths.displayText("~/.fx/settings.json")),
                });
            },
        }
        return try out.toOwnedSlice();
    }
};

/// A settings value as `fx config` prints it: text and numbers as they are,
/// lists and objects as compact JSON.
fn writeConfigValue(writer: *std.Io.Writer, alloc: Allocator, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try writeTerminalSafe(writer, alloc, text),
        .number_string => |text| try writeTerminalSafe(writer, alloc, text),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .null => try writer.writeAll("null"),
        .array, .object => {
            var json: std.Io.Writer.Allocating = .init(alloc);
            defer json.deinit();
            try text_utils.writeJsonCompact(value, &json.writer);
            try writeTerminalSafe(writer, alloc, json.written());
        },
    }
}

/// One theme `fx theme list` shows.
pub const ThemeEntrySnapshot = struct {
    name: []const u8,
    /// `reserved`, `shipped`, `file`, or `mod`.
    source: []const u8,
    /// `light`, `dark`, `both`, or null for a file that does not load.
    mode: ?[]const u8,
    /// What `/theme` says about it.
    about: []const u8,
    file: ?[]const u8 = null,
    mod: ?[]const u8 = null,
    problem: ?[]const u8 = null,
    current: bool = false,
};

/// Widest name column `fx theme list` pads to, so one long file name does
/// not push every row's text off the screen.
const theme_list_name_columns = 32;

pub const ThemeListSnapshot = struct {
    /// In the order `/theme` lists them.
    themes: []const ThemeEntrySnapshot,
    /// A themes folder held more files than fx lists, so some are left out.
    capped: bool = false,
    /// Most files fx lists from one folder.
    cap: usize,

    pub fn render(self: ThemeListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: ThemeListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var name_width: usize = 0;
        for (self.themes) |theme| name_width = @max(name_width, text_utils.terminalSafeVisibleWidth(theme.name));
        name_width = @min(name_width, theme_list_name_columns);
        for (self.themes) |theme| {
            try out.writer.writeAll(if (theme.current) "* " else "  ");
            try writeThemeText(&out.writer, arena, theme.name, theme_text_max_bytes);
            const width = text_utils.terminalSafeVisibleWidth(theme.name);
            try out.writer.splatByteAll(' ', (if (width < name_width) name_width - width else 0) + 2);
            try writeSafeInline(&out.writer, arena, theme.about, 240);
            try out.writer.writeByte('\n');
        }
        if (self.capped) try out.writer.print("fx lists at most {d} files from each themes folder, so some files are left out\n", .{self.cap});
        return try out.toOwnedSlice();
    }

    fn renderJson(self: ThemeListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("theme_list"), .count = self.themes.len, .capped = self.capped });
        try j.beginArrayField("themes");
        for (self.themes, 0..) |theme, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{
                .name = theme.name,
                .source = theme.source,
                .mode = theme.mode,
                .about = theme.about,
                .file = theme.file,
                .mod = theme.mod,
                .problem = theme.problem,
                .current = theme.current,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// Most bytes of a theme file path, or of a sentence that names one, in text
/// output: a path of up to 4096 bytes with each byte escaped in up to 4, and
/// the words around it, so a long name is never cut before its reason.
const theme_text_max_bytes = 20 * 1024;

/// One problem with a theme: why its value does not show as set, or a key
/// or value in its file. `fx theme show` and `fx theme check` list these.
pub const ThemeProblemSnapshot = struct {
    /// The file the problem is in, or null when there is no file.
    file: ?[]const u8 = null,
    /// Where in the file, as `colors.divider`; null for the whole file or
    /// the whole value, and then `why` is a whole sentence.
    key: ?[]const u8 = null,
    /// `error` when fx shows other colors instead, `warning` when it
    /// ignores a key or does without colors by design.
    level: []const u8,
    /// Why, after `key` and `value` when there is a key.
    why: []const u8,
    /// The reason from the parser's closed set, as `unknown_key`.
    issue: ?[]const u8 = null,
    /// The string the key holds, when it holds one.
    value: ?[]const u8 = null,
    /// The closest key fx reads, for one it does not.
    suggestion: ?[]const u8 = null,

    fn isError(self: ThemeProblemSnapshot) bool {
        return std.mem.eql(u8, self.level, "error");
    }

    /// `colors.divider "red" is not a color: ...; did you mean ...?`, or
    /// `why` alone when there is no key.
    fn writeSentence(self: ThemeProblemSnapshot, w: *std.Io.Writer, arena: Allocator) !void {
        const key = self.key orelse return writeThemeText(w, arena, self.why, theme_text_max_bytes);
        try writeThemeText(w, arena, key, 256);
        if (self.value) |value| {
            try w.writeAll(" \"");
            try writeThemeText(w, arena, value, 256);
            try w.writeByte('"');
        }
        try w.writeByte(' ');
        try writeThemeText(w, arena, self.why, theme_text_max_bytes);
        if (self.suggestion) |name| try w.print("; did you mean {s}?", .{name});
    }

    fn writeJson(self: ThemeProblemSnapshot, j: *JsonOut) !void {
        try j.obj(.{
            .file = self.file,
            .key = self.key,
            .level = self.level,
            .why = self.why,
            .issue = self.issue,
            .value = self.value,
            .suggestion = self.suggestion,
        });
    }
};

/// One file `fx theme check` read.
pub const ThemeFileCheckSnapshot = struct {
    file: []const u8,
    /// The mod that has the file, or null.
    mod: ?[]const u8 = null,
    /// `light` or `dark`; null when it does not load.
    mode: ?[]const u8,
    problems: []const ThemeProblemSnapshot = &.{},
    /// Problems past the report's limit, counted and not listed.
    left_out: usize = 0,
};

pub const ThemeCheckSnapshot = struct {
    /// The name or path checked.
    target: []const u8,
    /// `loads`, `broken`, `missing`, `shipped`, `reserved`, or `in_two_mods`.
    outcome: []const u8,
    /// The last line of text output, which says the outcome.
    summary: []const u8,
    files: []const ThemeFileCheckSnapshot = &.{},
    /// Problems with the name itself, in no file, such as no theme by it.
    problems: []const ThemeProblemSnapshot = &.{},
    errors: usize = 0,
    warnings: usize = 0,

    pub fn render(self: ThemeCheckSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: ThemeCheckSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;
        for (self.files) |file| {
            try writeThemeText(w, arena, file.file, theme_text_max_bytes);
            if (file.mode) |mode| try w.print(", {s}", .{mode});
            try w.writeByte('\n');
            for (file.problems) |problem| {
                try w.writeAll(if (problem.isError()) "  error    " else "  warning  ");
                try problem.writeSentence(w, arena);
                try w.writeByte('\n');
            }
            if (file.left_out > 0) try w.print("  and {d} more\n", .{file.left_out});
        }
        try writeThemeText(w, arena, self.summary, 4096);
        try w.writeByte('\n');
        return try out.toOwnedSlice();
    }

    fn renderJson(self: ThemeCheckSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("theme_check"),
            .target = self.target,
            .outcome = self.outcome,
            .summary = self.summary,
            .errors = self.errors,
            .warnings = self.warnings,
        });
        try j.beginArrayField("files");
        for (self.files, 0..) |file, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{ .file = file.file, .mod = file.mod, .mode = file.mode, .left_out = file.left_out });
        }
        try j.endArray();
        try j.beginArrayField("problems");
        var first = true;
        for (self.problems) |problem| {
            if (!first) try j.w.writeByte(',');
            first = false;
            try problem.writeJson(&j);
        }
        for (self.files) |file| {
            for (file.problems) |problem| {
                if (!first) try j.w.writeByte(',');
                first = false;
                try problem.writeJson(&j);
            }
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// The theme a run uses, as `fx theme show` reports it.
pub const ThemeShowSnapshot = struct {
    /// The theme value: `fx`, `off`, `light`, `dark`, or a name.
    value: []const u8,
    /// `env`, `global`, `workspace`, or `default`, as `fx config get` says.
    origin: []const u8,
    /// `FX_THEME` when `origin` is `env`.
    variable: ?[]const u8 = null,
    /// The value whose colors show: `value`, or `fx` when it does not load.
    shown: []const u8,
    /// `reserved`, `shipped`, `file`, or `mod`, for `shown`.
    source: []const u8,
    file: ?[]const u8 = null,
    mod: ?[]const u8 = null,
    /// `light` or `dark`: the mode of the colors fx shows.
    mode: []const u8,
    /// The `#rrggbb` background the theme that shows gives the terminal, or
    /// null when the terminal keeps its own.
    background: ?[]const u8 = null,
    /// `light`, `dark`, or null when nothing says.
    terminal_mode: ?[]const u8,
    /// `pin`, `colorfgbg`, or `unknown`.
    terminal_mode_from: []const u8,
    problems: []const ThemeProblemSnapshot = &.{},
    /// Problems past the report's limit, counted and not listed.
    left_out: usize = 0,

    pub fn render(self: ThemeShowSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: ThemeShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;
        try w.writeAll("theme     ");
        try writeThemeText(w, arena, self.value, 128);
        try w.writeAll(if (std.mem.eql(u8, self.origin, "env"))
            ", from FX_THEME\n"
        else if (std.mem.eql(u8, self.origin, "global"))
            ", from settings.json\n"
        else if (std.mem.eql(u8, self.origin, "workspace"))
            ", from this workspace in settings.json\n"
        else
            ", the default\n");
        try w.writeAll("shows     ");
        try writeThemeText(w, arena, self.shown, 128);
        if (self.file) |file| {
            try w.writeAll(", ");
            try writeThemeText(w, arena, file, theme_text_max_bytes);
        } else if (self.mod) |mod| {
            try w.writeAll(", from mod ");
            try writeThemeText(w, arena, mod, 128);
        }
        try w.writeAll("\nmode      ");
        try w.writeAll(self.mode);
        if (self.background) |background| {
            try w.writeAll(", with background ");
            try w.writeAll(background);
        }
        try w.writeAll("\nterminal  ");
        if (self.terminal_mode) |mode| {
            try w.writeAll(mode);
            try w.writeAll(if (std.mem.eql(u8, self.terminal_mode_from, "pin"))
                ", fixed by the theme value\n"
            else
                ", from COLORFGBG\n");
        } else {
            try w.writeAll("unknown: nothing says whether it is light or dark, so fx shows dark colors\n");
        }
        for (self.problems) |problem| {
            try w.writeAll(if (problem.isError()) "problem   " else "note      ");
            try problem.writeSentence(w, arena);
            try w.writeByte('\n');
        }
        if (self.left_out > 0) try w.print("note      and {d} more\n", .{self.left_out});
        return try out.toOwnedSlice();
    }

    fn renderJson(self: ThemeShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("theme"),
            .value = self.value,
            .origin = self.origin,
            .variable = omitStr(self.variable),
            .shown = self.shown,
            .source = self.source,
            .file = self.file,
            .mod = self.mod,
            .mode = self.mode,
            .background = self.background,
            .terminal_mode = self.terminal_mode,
            .terminal_mode_from = self.terminal_mode_from,
            .left_out = self.left_out,
        });
        try j.beginArrayField("problems");
        for (self.problems, 0..) |problem, i| {
            if (i > 0) try j.w.writeByte(',');
            try problem.writeJson(&j);
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const WorkspaceSnapshot = struct {
    primary_directory: []const u8,
    saved_suppressed: bool,
    additional_directories: []const workspace_access.Entry,
    mutation: ?workspace_commands.Mutation = null,

    pub fn fromAccess(primary_directory: []const u8, access: *const workspace_access.WorkspaceAccess) WorkspaceSnapshot {
        return .{
            .primary_directory = primary_directory,
            .saved_suppressed = access.saved_suppressed,
            .additional_directories = access.entries,
        };
    }

    pub fn render(self: WorkspaceSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return self.renderLines(alloc, "[workspace] ", true);
    }

    pub fn renderInteractiveBody(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return self.renderLines(alloc, "", false);
    }

    noinline fn renderLines(self: WorkspaceSnapshot, alloc: Allocator, prefix: []const u8, trailing_newline: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll(prefix);
        try w.writeAll("primary=");
        try writeTerminalSafe(w, alloc, self.primary_directory);
        try w.writeByte('\n');
        try w.writeAll(prefix);
        try w.writeAll("saved_suppressed=");
        try writeBool(w, self.saved_suppressed);
        try w.writeAll(" limit=");
        try writeDecU64(w, workspace_access.max_additional_directories);
        try w.writeByte('\n');
        if (self.mutation) |mutation| {
            try w.writeAll(prefix);
            try w.writeAll(mutation.action);
            if (mutation.path) |path| {
                try w.writeByte(' ');
                try writeTerminalSafe(w, alloc, path);
            }
            try w.writeAll(" saved_changed=");
            try writeBool(w, mutation.saved_changed);
            try w.writeAll(" runtime_changed=");
            try writeBool(w, mutation.runtime_changed);
            try w.writeAll(" launch_flag_can_restore=");
            try writeBool(w, mutation.launch_flag_can_restore);
            try w.writeByte('\n');
            if (mutation.launch_flag_can_restore) {
                try w.writeAll(prefix);
                try w.writeAll("warning: repeating --add-dir can restore removed access on the next launch\n");
            }
        }
        try w.writeAll(prefix);
        if (self.additional_directories.len == 0) {
            try w.writeAll(if (trailing_newline) "additional directories: (none)\n" else "additional directories: (none)");
            return try out.toOwnedSlice();
        }
        try w.writeAll("additional directories:\n");
        for (self.additional_directories, 0..) |entry, index| {
            try w.writeAll(" - ");
            try writeTerminalSafe(w, alloc, entry.path);
            try w.writeAll(" saved=");
            try writeBool(w, entry.saved);
            try w.writeAll(" command_line=");
            try writeBool(w, entry.command_line);
            try w.writeAll(" available=");
            try writeBool(w, entry.available);
            try w.writeAll(" active=");
            try writeBool(w, entry.active);
            if (trailing_newline or index + 1 < self.additional_directories.len) try w.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const action = if (self.mutation) |mutation| mutation.action else "list";
        const changed = if (self.mutation) |mutation| mutation.saved_changed or mutation.runtime_changed else false;
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("workspace"),
            .action = action,
            .changed = changed,
            .primary_directory = self.primary_directory,
            .saved_suppressed = self.saved_suppressed,
            .limit = u64Val(workspace_access.max_additional_directories),
        });
        if (self.mutation) |mutation| {
            try j.fields(.{
                .path = omitStr(mutation.path),
                .saved_changed = mutation.saved_changed,
                .runtime_changed = mutation.runtime_changed,
                .launch_flag_can_restore = mutation.launch_flag_can_restore,
            });
        }
        try j.beginArrayField("additional_directories");
        for (self.additional_directories, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .path = entry.path,
                .saved = entry.saved,
                .command_line = entry.command_line,
                .available = entry.available,
                .active = entry.active,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

fn writeTerminalSafe(writer: *std.Io.Writer, alloc: Allocator, raw: []const u8) !void {
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try writer.writeAll(encoded.bytes);
}

/// A terminal-safe copy of `raw`, allocated with `alloc`.
fn safeText(alloc: Allocator, raw: []const u8) ![]const u8 {
    return (try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize))).bytes;
}

/// How many entries a panel list holds, or `none`.
fn countText(alloc: Allocator, count: usize) ![]const u8 {
    return if (count == 0) "none" else alloc.print("{d}", .{count});
}

fn gatewayProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    const source = auth.active_source orelse return auth.gateway_connected;
    return auth.gateway_connected or (source != .chatgpt_subscription and
        source != .grok_subscription and
        source != .gemini_api_key and
        source != .google_subscription and
        source != .configured);
}

fn chatGptProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.chatgpt_connected or auth.active_source == .chatgpt_subscription;
}

fn grokProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.grok_connected or auth.active_source == .grok_subscription;
}

fn googleProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.google_connected or auth.active_source == .google_subscription or auth.active_source == .gemini_api_key;
}

fn writeConnectedProvidersText(writer: *std.Io.Writer, auth: auth_runtime.StatusSnapshot) !void {
    var wrote_provider = false;
    if (gatewayProviderConnected(auth)) {
        try writer.writeAll("Vercel AI Gateway");
        wrote_provider = true;
    }
    if (chatGptProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Codex");
        if (!wrote_provider) try writer.writeAll("Codex");
        wrote_provider = true;
    }
    if (grokProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Grok");
        if (!wrote_provider) try writer.writeAll("Grok");
        wrote_provider = true;
    }
    if (googleProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Google");
        if (!wrote_provider) try writer.writeAll("Google");
        wrote_provider = true;
    }
    if (!wrote_provider) try writer.writeAll("none");
}

/// What `fx doctor` found when it checked one configured MCP server.
pub const McpServerResult = struct {
    /// The server's name, as the runtime knows it.
    name: []const u8,
    connection: Connection,
    authentication: Authentication,

    pub const Connection = enum { not_checked, ready, failed, timed_out };
    pub const Authentication = enum { not_checked, ok, needs_login };
};

pub const McpLocalSnapshot = struct {
    servers: []const mcp_health.ConfiguredServerSnapshot = &.{},
    configuration_issues: []const mcp_health.ConfigurationIssue = &.{},
    inspection_error: ?[]const u8 = null,
    /// `checked` once doctor has asked each server for its tools.
    connection_check: enum { not_checked, checked } = .not_checked,
    /// What doctor found for each server it checked. A server with no entry
    /// reads `not_checked`, as every server does for `fx status`.
    results: []const McpServerResult = &.{},

    fn resultFor(self: McpLocalSnapshot, name: []const u8) McpServerResult {
        for (self.results) |result| if (std.mem.eql(u8, result.name, name)) return result;
        return .{ .name = name, .connection = .not_checked, .authentication = .not_checked };
    }

    fn writeText(self: McpLocalSnapshot, writer: *std.Io.Writer, alloc: Allocator, prefix: []const u8) !void {
        try writer.writeByte('[');
        try writer.writeAll(prefix);
        try writer.writeAll("] mcp_connection_check=");
        try writer.writeAll(@tagName(self.connection_check));
        try writer.writeAll("\n[");
        try writer.writeAll(prefix);
        try writer.writeAll("] mcp_servers=");
        try writeDecU64(writer, self.servers.len);
        try writer.writeAll(" mcp_configuration_issues=");
        try writeDecU64(writer, self.configuration_issues.len);
        try writer.writeByte('\n');
        for (self.servers) |server| {
            const result = self.resultFor(server.configured_name);
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_server=");
            try writeTerminalSafe(writer, alloc, server.configured_name);
            try writer.writeAll(" source=");
            try writer.writeAll(@tagName(server.source));
            try writer.writeAll(" scope=");
            try writer.writeAll(@tagName(server.scope));
            try writer.writeAll(" admission=");
            try writer.writeAll(if (server.workspace_admission) |admission| @tagName(admission) else "not_applicable");
            try writer.writeAll(" transport=");
            try writer.writeAll(@tagName(server.transport));
            try writer.writeAll(" connection=");
            try writer.writeAll(@tagName(result.connection));
            try writer.writeAll(" authentication=");
            try writer.writeAll(@tagName(result.authentication));
            try writer.writeByte('\n');
        }
        for (self.configuration_issues) |issue| {
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_configuration_issue=");
            try writeTerminalSafe(writer, alloc, issue.message);
            try writer.writeByte('\n');
        }
        if (self.inspection_error) |error_name| {
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_inspection_error=");
            try writer.writeAll(error_name);
            try writer.writeByte('\n');
        }
    }

    fn writeJson(self: McpLocalSnapshot, writer: *std.Io.Writer) !void {
        var j: JsonOut = .{ .w = writer };
        try j.beginObj();
        try j.fields(.{ .connection_check = @tagName(self.connection_check) });
        try j.beginArrayField("servers");
        for (self.servers, 0..) |server, index| {
            if (index > 0) try j.w.writeByte(',');
            const result = self.resultFor(server.configured_name);
            var sj: JsonOut = .{ .w = j.w, .stringify_strings = true };
            try sj.obj(.{
                .name = server.configured_name,
                .source = @tagName(server.source),
                .scope = @tagName(server.scope),
                .admission = optStr(if (server.workspace_admission) |a| @tagName(a) else null),
                .required = server.required,
                .transport = @tagName(server.transport),
                .connection = @tagName(result.connection),
                .authentication = @tagName(result.authentication),
            });
        }
        try j.endArray();
        try j.beginArrayField("configuration_issues");
        for (self.configuration_issues, 0..) |issue, index| {
            if (index > 0) try j.w.writeByte(',');
            try text_utils.writeJsonCompact(issue.message, j.w);
        }
        try j.endArray();
        try j.fields(.{ .inspection_error = self.inspection_error });
        try j.endObj();
    }
};

/// What `fx status` says about the hooks in this workspace: the counts of the same load `fx hook list`
/// makes. The other fields are counts; `problems` lists each problem, for `fx doctor`.
pub const HooksSummary = struct {
    enabled: bool,
    count: usize,
    trusted: usize,
    waiting: usize,
    /// Hooks that changed since they were trusted. They do not run until the person trusts them again.
    changed: usize = 0,
    disabled: usize,
    trust_refused: bool,
    problems: []const HookProblem,
};

/// The hooks state a status snapshot carries. `not_checked` leaves the hooks out, as the `/status`
/// panel does. `unavailable` says the hook files could not be read; the trace says why.
pub const HooksStatus = union(enum) {
    not_checked,
    unavailable,
    summary: HooksSummary,
};

noinline fn writeHooksText(writer: *std.Io.Writer, hooks: HooksStatus) !void {
    switch (hooks) {
        .not_checked => {},
        .unavailable => try writer.writeAll("[status] hooks=unavailable\n"),
        .summary => |summary| {
            if (!summary.enabled) return writer.writeAll("[status] hooks=off (experimental.hooks)\n");
            try writer.writeAll("[status] hooks=");
            try writeDecU64(writer, summary.count);
            try writer.writeAll(" (");
            try writeDecU64(writer, summary.trusted);
            try writer.writeAll(" trusted, ");
            try writeDecU64(writer, summary.waiting);
            try writer.writeAll(" waiting for trust");
            if (summary.changed > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.changed);
                try writer.writeAll(" changed");
            }
            if (summary.disabled > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.disabled);
                try writer.writeAll(" disabled");
            }
            if (summary.problems.len > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.problems.len);
                try writer.writeAll(if (summary.problems.len == 1) " problem" else " problems");
            }
            if (summary.trust_refused) try writer.writeAll("; the trust file was refused");
            try writer.writeAll(")\n");
        },
    }
}

pub const ModProviderView = struct {
    name: []const u8,
    protocol: []const u8,
    base_url: []const u8,
    command: ?[]const []const u8 = null,
    /// Each environment variable whose value the connection sends to
    /// `base_url`, so the person sees which secrets a mod's provider reads.
    sends: []const ModProviderSend = &.{},
};

pub const ModProviderSend = struct {
    env: []const u8,
    header: []const u8,
};

pub const ModProfileView = struct {
    name: []const u8,
    permission_mode_ignored: bool = false,
};

pub const ModMcpHeader = struct {
    name: []const u8,
    /// The environment variable the header's value comes from, or null for a fixed value.
    env: ?[]const u8 = null,
};

pub const ModMcpView = struct {
    name: []const u8,
    transport: []const u8,
    /// A stdio server's program as the mod wrote it, relative to the mod folder.
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    /// Each environment variable the server reads, once.
    variables: []const []const u8 = &.{},
    headers: []const ModMcpHeader = &.{},
};

pub const ModAssetsView = struct {
    skills: []const []const u8 = &.{},
    /// Valid skills past the listed ones; the list holds at most the scanner's cap.
    skills_more: usize = 0,
    profiles: []const ModProfileView = &.{},
    profiles_more: usize = 0,
    themes: []const []const u8 = &.{},
    themes_more: usize = 0,
    mcp: []const ModMcpView = &.{},
};

const max_mod_preview_assets: usize = 32;

pub const ModEntrySnapshot = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    status: []const u8,
    on: bool,
    source: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    pinned: bool = false,
    path: ?[]const u8 = null,
    err: ?[]const u8 = null,
};

pub const ModListSnapshot = struct {
    mods: []const ModEntrySnapshot,
    over_limit: bool = false,
    empty_hint: []const u8 = "fx mod",

    pub fn render(self: ModListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.mods.len == 0) {
            try out.writer.print("No mods installed. Add one with: {s} add <folder|url>\n", .{self.empty_hint});
            return try out.toOwnedSlice();
        }

        const headers = [_][]const u8{ "NAME", "VERSION", "STATUS", "SOURCE" };
        const rows = try alloc.alloc([4][]const u8, self.mods.len);
        defer alloc.free(rows);
        var widths: [3]usize = .{ headers[0].len, headers[1].len, headers[2].len };

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        for (self.mods, rows) |entry, *row| {
            const safe_name = (try text_utils.encodeTerminalSafeInline(arena, entry.name, 128)).bytes;
            const safe_ver = if (entry.version) |v| (try text_utils.encodeTerminalSafeInline(arena, v, 64)).bytes else "-";
            const safe_src = if (entry.source) |s| (try text_utils.encodeTerminalSafeInline(arena, s, 240)).bytes else "-";
            row.* = .{ safe_name, safe_ver, entry.status, safe_src };
            for (0..3) |k| widths[k] = @max(widths[k], text_utils.terminalSafeVisibleWidth(row[k]));
        }

        try writeAlignedRow(&out.writer, headers, widths);
        for (rows, self.mods) |row, entry| {
            try writeAlignedRow(&out.writer, row, widths);
            if (entry.err) |msg| {
                const safe_msg = (try text_utils.encodeTerminalSafeInline(arena, msg, 240)).bytes;
                try out.writer.print("  error: {s}\n", .{safe_msg});
            }
        }
        if (self.over_limit) {
            try out.writer.writeAll("More than 32 mods are installed; extra mods were skipped.\n");
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_list"),
            .count = self.mods.len,
            .over_limit = self.over_limit,
        });
        try j.beginArrayField("mods");
        for (self.mods, 0..) |entry, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{
                .name = entry.name,
                .version = entry.version,
                .status = entry.status,
                .on = entry.on,
                .source = entry.source,
                .ref = entry.ref,
                .commit = entry.commit,
                .pinned = entry.pinned,
                .path = entry.path,
                .@"error" = entry.err,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ModShowSnapshot = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    status: []const u8,
    on: bool,
    description: []const u8 = "",
    source: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    pinned: bool = false,
    path: ?[]const u8 = null,
    err: ?[]const u8 = null,
    providers: []const ModProviderView = &.{},
    assets: ModAssetsView = .{},

    pub fn render(self: ModShowSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;

        try writeSafeInline(w, arena, self.name, 128);
        try w.writeAll("\n  status       ");
        try w.writeAll(self.status);
        try w.writeByte('\n');
        if (self.version) |v| try writeModKvLine(w, arena, "  version      ", v, 128);
        if (std.mem.trim(u8, self.description, &std.ascii.whitespace).len > 0) try writeModKvLine(w, arena, "  description  ", self.description, 512);
        if (self.source) |s| try writeModKvLine(w, arena, "  source       ", s, 1024);
        if (self.ref) |r| try writeModKvLine(w, arena, "  ref          ", r, 256);
        if (self.commit) |c| try writeModKvLine(w, arena, "  commit       ", c, 64);
        if (self.path) |p| try writeModKvLine(w, arena, "  path         ", p, 1024);
        if (self.err) |e| try writeModKvLine(w, arena, "  error        ", e, 256);
        try writeModProvidersText(w, arena, self.providers);
        try writeModAssetsText(w, arena, self.assets);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_show"),
            .name = self.name,
            .version = self.version,
            .status = self.status,
            .on = self.on,
            .description = self.description,
            .source = self.source,
            .ref = self.ref,
            .commit = self.commit,
            .pinned = self.pinned,
            .path = self.path,
            .@"error" = self.err,
        });
        try writeModProvidersJson(&j, self.providers);
        try writeModAssetsJson(&j, self.assets);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ModInstallPreviewSnapshot = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8 = "",
    source: []const u8,
    commit: ?[]const u8 = null,
    providers: []const ModProviderView = &.{},
    assets: ModAssetsView = .{},

    pub fn render(self: ModInstallPreviewSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModInstallPreviewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;

        try w.writeAll("Mod: ");
        try writeSafeInline(w, arena, self.name, 128);
        try w.writeAll(" (");
        try writeSafeInline(w, arena, self.version, 64);
        try w.writeAll(")\n");
        try writeModKvLine(w, arena, "  source       ", self.source, 1024);
        if (self.commit) |c| try writeModKvLine(w, arena, "  commit       ", c, 64);
        if (std.mem.trim(u8, self.description, &std.ascii.whitespace).len > 0) try writeModKvLine(w, arena, "  description  ", self.description, 512);
        try writeModProvidersText(w, arena, self.providers);
        try writeModAssetsText(w, arena, self.assets);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModInstallPreviewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_preview"),
            .name = self.name,
            .version = self.version,
            .description = self.description,
            .source = self.source,
            .commit = self.commit,
        });
        try writeModProvidersJson(&j, self.providers);
        try writeModAssetsJson(&j, self.assets);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// Theme names, paths, and sentences as `fx theme --json` gives them: escaped,
/// with each space kept.
noinline fn writeThemeText(w: *std.Io.Writer, arena: Allocator, value: []const u8, max_len: usize) !void {
    try w.writeAll((try text_utils.encodeTerminalSafe(arena, value, max_len)).bytes);
}

noinline fn writeSafeInline(w: *std.Io.Writer, arena: Allocator, value: []const u8, max_len: usize) !void {
    try w.writeAll((try text_utils.encodeTerminalSafeInline(arena, value, max_len)).bytes);
}

noinline fn writeModKvLine(w: *std.Io.Writer, arena: Allocator, label: []const u8, value: []const u8, max_len: usize) !void {
    try w.writeAll(label);
    try writeSafeInline(w, arena, value, max_len);
    try w.writeByte('\n');
}

noinline fn writeModCountHeader(w: *std.Io.Writer, label: []const u8, count: usize) !void {
    try w.writeAll(label);
    try writeDecU64(w, count);
    try w.writeByte('\n');
}

noinline fn writeAndMoreLine(w: *std.Io.Writer, prefix: []const u8, count: usize, suffix: []const u8) !void {
    try w.writeAll(prefix);
    try writeDecU64(w, count);
    try w.writeAll(suffix);
}

fn writeAlignedRow(w: *std.Io.Writer, row: [4][]const u8, widths: [3]usize) !void {
    for (0..3) |k| {
        try w.writeAll(row[k]);
        try w.splatByteAll(' ', widths[k] - text_utils.terminalSafeVisibleWidth(row[k]) + 2);
    }
    try w.writeAll(row[3]);
    try w.writeByte('\n');
}

fn writeModProvidersText(w: *std.Io.Writer, arena: Allocator, providers: []const ModProviderView) !void {
    if (providers.len == 0) return;
    try writeModCountHeader(w, "  providers    ", providers.len);
    for (providers) |p| {
        try w.writeAll("    ");
        try writeSafeInline(w, arena, p.name, 128);
        try w.writeAll("  ");
        try w.writeAll(p.protocol);
        try w.writeAll("  ");
        try writeSafeInline(w, arena, p.base_url, 1024);
        try w.writeByte('\n');
        if (p.command) |argv| {
            try w.writeAll("      runs");
            for (argv) |arg| {
                try w.writeByte(' ');
                try writeSafeInline(w, arena, arg, 1024);
            }
            try w.writeByte('\n');
        }
        for (p.sends) |send| {
            try w.writeAll("      sends $");
            try writeSafeInline(w, arena, send.env, 128);
            try w.writeAll(" in header ");
            try writeSafeInline(w, arena, send.header, 128);
            try w.writeByte('\n');
        }
    }
}

noinline fn writeModProvidersJson(j: *JsonOut, providers: []const ModProviderView) !void {
    try j.beginArrayField("providers");
    for (providers, 0..) |p, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.beginObj();
        try j.fields(.{
            .name = p.name,
            .protocol = p.protocol,
            .base_url = p.base_url,
            .command = p.command,
        });
        try j.beginArrayField("sends");
        for (p.sends, 0..) |send, si| {
            if (si > 0) try j.w.writeByte(',');
            try j.obj(send);
        }
        try j.endArray();
        try j.endObj();
    }
    try j.endArray();
}

fn writeModAssetsText(w: *std.Io.Writer, arena: Allocator, assets: ModAssetsView) !void {
    try writeModAssetNameList(w, arena, "  skills       ", assets.skills, assets.skills_more);
    const profile_total = assets.profiles.len + assets.profiles_more;
    if (profile_total > 0) {
        try writeModCountHeader(w, "  profiles     ", profile_total);
        const shown = @min(assets.profiles.len, max_mod_preview_assets);
        for (assets.profiles[0..shown]) |profile| {
            try w.writeAll("    ");
            try writeSafeInline(w, arena, profile.name, 128);
            if (profile.permission_mode_ignored) try w.writeAll("  (fx ignores its permission_mode)");
            try w.writeByte('\n');
        }
        if (profile_total > shown) try writeAndMoreLine(w, "    and ", profile_total - shown, " more\n");
    }
    try writeModAssetNameList(w, arena, "  themes       ", assets.themes, assets.themes_more);
    try writeModMcpText(w, arena, assets.mcp);
}

fn writeModMcpText(w: *std.Io.Writer, arena: Allocator, servers: []const ModMcpView) !void {
    if (servers.len == 0) return;
    try writeModCountHeader(w, "  mcp          ", servers.len);
    const shown = @min(servers.len, max_mod_preview_assets);
    for (servers[0..shown]) |server| {
        try w.writeAll("    ");
        try writeSafeInline(w, arena, server.name, 128);
        try w.writeAll("  ");
        try w.writeAll(server.transport);
        try w.writeAll("  ");
        if (server.command) |command| {
            try writeSafeInline(w, arena, command, 1024);
            for (server.args) |arg| {
                try w.writeByte(' ');
                try writeSafeInline(w, arena, arg, 1024);
            }
        } else if (server.url) |url| {
            try writeSafeInline(w, arena, url, 1024);
        }
        try w.writeByte('\n');
        if (server.variables.len > 0) {
            try w.writeAll("      uses ");
            const names = @min(server.variables.len, max_mod_preview_assets);
            for (server.variables[0..names], 0..) |name, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeByte('$');
                try writeSafeInline(w, arena, name, 128);
            }
            if (server.variables.len > names) try writeAndMoreLine(w, ", and ", server.variables.len - names, " more");
            try w.writeByte('\n');
        }
        const headers = @min(server.headers.len, max_mod_preview_assets);
        for (server.headers[0..headers]) |header| {
            try w.writeAll("      header ");
            try writeSafeInline(w, arena, header.name, 128);
            if (header.env) |env| {
                try w.writeAll(" from $");
                try writeSafeInline(w, arena, env, 128);
            }
            try w.writeByte('\n');
        }
        if (server.headers.len > headers) try writeAndMoreLine(w, "      and ", server.headers.len - headers, " more headers\n");
    }
    if (servers.len > shown) try writeAndMoreLine(w, "    and ", servers.len - shown, " more\n");
}

/// Writes the header with every valid entry counted, the first listed entries,
/// and "and N more" for the rest, listed or not.
fn writeModAssetNameList(w: *std.Io.Writer, arena: Allocator, label: []const u8, items: []const []const u8, more: usize) !void {
    const total = items.len + more;
    if (total == 0) return;
    try writeModCountHeader(w, label, total);
    const shown = @min(items.len, max_mod_preview_assets);
    for (items[0..shown]) |item| {
        try writeModKvLine(w, arena, "    ", item, 128);
    }
    if (total > shown) try writeAndMoreLine(w, "    and ", total - shown, " more\n");
}

/// Each list holds the first listed entries; `<list>_more_count` counts the
/// valid entries past them, so a list's full size is its length plus that count.
noinline fn writeModAssetsJson(j: *JsonOut, assets: ModAssetsView) !void {
    try j.fields(.{
        .skills = assets.skills,
        .skills_more_count = assets.skills_more,
    });
    try j.beginArrayField("profiles");
    for (assets.profiles, 0..) |profile, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.obj(profile);
    }
    try j.endArray();
    try j.fields(.{
        .profiles_more_count = assets.profiles_more,
        .themes = assets.themes,
        .themes_more_count = assets.themes_more,
    });
    try writeModMcpJson(j, assets.mcp);
}

noinline fn writeModMcpJson(j: *JsonOut, servers: []const ModMcpView) !void {
    try j.beginArrayField("mcp");
    for (servers, 0..) |server, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.beginObj();
        try j.fields(.{
            .name = server.name,
            .transport = server.transport,
            .command = server.command,
            .args = server.args,
            .url = server.url,
            .variables = server.variables,
        });
        try j.beginArrayField("headers");
        for (server.headers, 0..) |header, hi| {
            if (hi > 0) try j.w.writeByte(',');
            try j.obj(header);
        }
        try j.endArray();
        try j.endObj();
    }
    try j.endArray();
}

pub const StatusSnapshot = struct {
    model: []const u8,
    /// Where startup found `model`: FX_MODEL, settings, or default.
    model_origin: ?[]const u8 = null,
    /// The reasoning effort a new session starts with, when the caller resolved one.
    effort: ?types.ReasoningEffort = null,
    provider_endpoint: ?[]const u8 = null,
    provider: model_provider.ProviderId = .gateway,
    update_channel: []const u8 = "stable",
    build_channel: []const u8 = "stable",
    build_revision: []const u8 = "",
    auth: auth_runtime.StatusSnapshot = .{},
    auth_help: ?[]const u8 = null,
    mcp: ?McpLocalSnapshot = null,
    mcp_config_error: ?[]const u8 = null,
    mcp_config_warning: ?mcp_contract.ProfileConfigWarning = null,
    permission_mode: types.PermissionMode,
    /// The session modes ACP offers and the one a new session starts in,
    /// when the caller has a mode registry with modes.
    modes: ?SessionModes = null,
    /// The slash commands ACP offers, so a client can show them before an
    /// ACP session exists. Empty when omitted.
    commands: []const SessionCommand = &.{},
    workspace_root: []const u8,
    /// The interactive shell's session, which only the `/status` panel
    /// shows. `fx status` runs outside any session and leaves it null.
    session: ?ShellSession = null,
    /// Why the profile settings could not be read, for the `/status` panel.
    /// The credential they select is then unknown, so no auth row is shown.
    settings_error: ?[]const u8 = null,
    /// fx's folder: `$FX_HOME`, or `~/.fx` expanded. Shown when set.
    fx_home: ?[]const u8 = null,
    history_turns: usize,
    session_permission_grants: usize,
    agent_step_limit: usize,
    /// Requested Ultrafast mode. The serving provider may still fall back.
    ultrafast_requested: bool = false,
    /// The hooks in this workspace. `fx status` fills it; the `/status` panel leaves it `.not_checked`.
    hooks: HooksStatus = .not_checked,

    pub const SessionModes = struct {
        current: []const u8,
        all: []const mode_contract.ModeSpec,
    };

    pub const SessionCommand = struct {
        name: []const u8,
        description: []const u8,
    };

    pub const native_acp_commands = [_]SessionCommand{
        .{ .name = "compact", .description = capitalized(command_specs.compact_description) },
        .{ .name = "rename", .description = capitalized(command_specs.rename_description) },
    };

    fn capitalized(comptime text: []const u8) []const u8 {
        comptime {
            var out = text[0..text.len].*;
            out[0] = std.ascii.toUpper(out[0]);
            const final = out;
            return &final;
        }
    }

    pub const ShellSession = union(enum) {
        /// No session could be created, so the shell saves nothing.
        unavailable,
        open: struct {
            id: []const u8,
            /// `fx --resume <id>` opens it now: its log is on disk (D90).
            saved: bool,
        },
    };

    /// The `/status` panel's rows, in order, the session first. Everything
    /// is allocated with `alloc`, which should be an arena.
    pub fn panelRows(self: StatusSnapshot, alloc: Allocator) ![]PanelRow {
        var rows: std.ArrayList(PanelRow) = .empty;
        if (self.session) |session| try rows.append(alloc, .{ .label = "Session", .value = switch (session) {
            .unavailable => "none · this shell can't save sessions",
            .open => |open| try alloc.print("{s} · {s}", .{
                try safeText(alloc, open.id),
                if (open.saved) "saved" else "not saved yet",
            }),
        } });
        try rows.append(alloc, .{ .label = "Model", .value = try safeText(alloc, self.model) });
        if (self.provider != .gateway) {
            // A configured provider's name lives in `self.provider`, this
            // call's copy, so it is copied out with the rest.
            try rows.append(alloc, .{ .label = "Provider", .value = try safeText(alloc, providerDisplayName(&self.provider)) });
        }
        if (self.provider_endpoint) |endpoint| {
            try rows.append(alloc, .{ .label = "Endpoint", .value = try safeText(alloc, endpoint) });
        }
        if (self.provider != .gateway) {
            var connections: std.Io.Writer.Allocating = .init(alloc);
            try self.writeConnections(&connections.writer);
            try rows.append(alloc, .{ .label = "Connected", .value = try safeText(alloc, connections.written()) });
        }
        if (self.settings_error) |error_name| {
            try rows.append(alloc, .{ .label = "Settings", .value = try alloc.print("couldn't be read: {s}", .{error_name}) });
        } else {
            var auth: std.Io.Writer.Allocating = .init(alloc);
            try writeTerminalSafe(&auth.writer, alloc, self.auth.activeSourceLabel());
            if (self.auth.expired) try auth.writer.writeAll(" · expired");
            if (self.auth.refreshable()) try auth.writer.writeAll(" · refreshable");
            try rows.append(alloc, .{ .label = "Auth", .value = auth.written() });
            if (self.auth_help) |help| try rows.append(alloc, .{ .label = "Auth help", .value = try safeText(alloc, help) });
            if (self.auth.team) |team| try rows.append(alloc, .{ .label = "Team", .value = try safeText(alloc, team) });
        }
        try rows.append(alloc, .{ .label = "Permissions", .value = permissions.permissionModeDisplayLabel(self.permission_mode) });
        try rows.append(alloc, .{ .label = "Workspace", .value = try safeText(alloc, self.workspace_root) });
        try rows.append(alloc, .{ .label = "Turns", .value = try alloc.print("{d}", .{self.history_turns}) });
        try rows.append(alloc, .{ .label = "Session grants", .value = try alloc.print("{d}", .{self.session_permission_grants}) });
        try rows.append(alloc, .{
            .label = "Step limit",
            .value = if (self.agent_step_limit == 0) "unlimited" else try alloc.print("{d}", .{self.agent_step_limit}),
        });
        try rows.append(alloc, .{ .label = "Ultrafast", .value = if (self.ultrafast_requested) "requested" else "not requested" });
        try rows.append(alloc, .{ .label = "Updates", .value = try safeText(alloc, self.update_channel) });
        try rows.append(alloc, .{
            .label = "Build",
            .value = if (self.build_revision.len > 0)
                try alloc.print("{s} · {s}", .{ try safeText(alloc, self.build_channel), try safeText(alloc, self.build_revision) })
            else
                try safeText(alloc, self.build_channel),
        });
        return rows.toOwnedSlice(alloc);
    }

    pub fn render(self: StatusSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        // Ids, names, and paths are outside text, so their escapes show as
        // text, as in the `/status` panel (R4.6).
        try writeKv(w, alloc, "[status] ", "=", .{
            .model = safeStr(self.model),
            .model_origin = omitStr(self.model_origin),
            .effort = omitStr(if (self.effort) |*e| e.label() else null),
            .model_source = omitSafeStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
            .provider_endpoint = omitSafeStr(self.provider_endpoint),
            .update_channel = self.update_channel,
            .build_channel = self.build_channel,
            .build_revision = omitStr(if (self.build_revision.len > 0) self.build_revision else null),
            .mcp_config_error = omitStr(self.mcp_config_error),
        });
        if (self.mcp_config_warning) |warning| {
            try w.writeAll("[status] mcp_config_warning=");
            try w.writeAll(@tagName(warning.cause));
            if (warning.key()) |key| {
                try w.writeAll(" key=");
                try writeTerminalSafe(w, alloc, key);
            }
            try w.writeAll(" additional_matches=");
            try writeDecU64(w, warning.additional_matches);
            try w.writeByte('\n');
        }
        var connections: std.Io.Writer.Allocating = .init(alloc);
        defer connections.deinit();
        if (self.provider != .gateway) try self.writeConnections(&connections.writer);
        try writeKv(w, alloc, "[status] ", "=", .{
            .auth = safeStr(self.auth.activeSourceLabel()),
            .connected_providers = omitSafeStr(if (self.provider != .gateway) connections.written() else null),
            .auth_refreshable = self.auth.refreshable(),
            .auth_expired = trueOnly(self.auth.expired),
            .auth_help = omitSafeStr(self.auth_help),
            .team = omitSafeStr(self.auth.team),
            .permission_mode = permissions.permissionModeDisplayLabel(self.permission_mode),
            .workspace = safeStr(self.workspace_root),
        });
        if (comptime experiment_build.included) try writeHooksText(w, self.hooks);
        try writeKv(w, alloc, "[status] ", "=", .{
            .fx_home = omitSafeStr(self.fx_home),
            .history_turns = self.history_turns,
            .session_permission_grants = self.session_permission_grants,
            .agent_step_limit = self.agent_step_limit,
            .ultrafast_requested = self.ultrafast_requested,
        });
        if (self.mcp) |mcp| try mcp.writeText(w, alloc, "status");
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    fn writeConnections(self: StatusSnapshot, writer: *std.Io.Writer) !void {
        if (self.provider == .configured and self.auth.active_source == .configured) {
            try writer.writeAll(self.provider.label());
            if (!gatewayProviderConnected(self.auth) and
                !chatGptProviderConnected(self.auth) and
                !grokProviderConnected(self.auth) and
                !googleProviderConnected(self.auth)) return;
            try writer.writeAll(", ");
        }
        try writeConnectedProvidersText(writer, self.auth);
    }

    pub fn writeJson(self: StatusSnapshot, writer: *std.Io.Writer) !void {
        var j: JsonOut = .{ .w = writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("status"),
            .model = self.model,
            .model_origin = omitStr(self.model_origin),
            .effort = omitStr(if (self.effort) |*e| e.label() else null),
            .model_source = omitStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
            .provider_endpoint = omitStr(self.provider_endpoint),
            .update_channel = self.update_channel,
            .build_channel = self.build_channel,
            .build_revision = self.build_revision,
            .mcp_config_error = omitStr(self.mcp_config_error),
        });
        if (self.mcp_config_warning) |warning| {
            try j.key("mcp_config_warning");
            try j.obj(.{
                .cause = @tagName(warning.cause),
                .key = warning.key(),
                .additional_matches = warning.additional_matches,
            });
        }
        try j.fields(.{ .auth = self.auth.activeSourceLabel() });
        if (self.provider != .gateway) {
            try j.beginArrayField("connected_providers");
            var wrote_provider = false;
            const addProv = struct {
                fn put(jw: *std.Io.Writer, wrote: *bool, label: []const u8) !void {
                    if (wrote.*) try jw.writeByte(',');
                    try text_utils.writeJsonCompact(label, jw);
                    wrote.* = true;
                }
            }.put;
            if (self.provider == .configured and self.auth.active_source == .configured) try addProv(j.w, &wrote_provider, self.provider.label());
            if (gatewayProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "vercel-ai-gateway");
            if (chatGptProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "codex");
            if (grokProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "grok");
            if (googleProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "google");
            try j.endArray();
        }
        try j.fields(.{
            .auth_refreshable = self.auth.refreshable(),
            .auth_expired = trueOnly(self.auth.expired),
            .auth_help = omitStr(self.auth_help),
            .team = omitStr(self.auth.team),
            .permission_mode = permissionModeLabel(self.permission_mode),
        });
        if (self.modes) |modes| {
            try j.fields(.{ .mode = modes.current });
            try j.beginArrayField("modes");
            for (modes.all, 0..) |mode, index| {
                if (index > 0) try j.w.writeByte(',');
                try j.obj(.{
                    .id = mode.id,
                    .name = mode.name,
                    .description = mode.description,
                });
            }
            try j.endArray();
        }
        if (self.commands.len > 0) {
            try j.key("commands");
            try std.json.Stringify.value(self.commands, .{}, j.w);
        }
        try j.fields(.{
            .workspace = self.workspace_root,
            .fx_home = omitStr(self.fx_home),
            .history_turns = self.history_turns,
            .session_permission_grants = self.session_permission_grants,
            .agent_step_limit = self.agent_step_limit,
            .ultrafast_requested = self.ultrafast_requested,
        });
        if (self.mcp) |mcp| {
            try j.key("mcp");
            try mcp.writeJson(j.w);
        }
        if (comptime experiment_build.included) {
            switch (self.hooks) {
                .not_checked => {},
                .unavailable => {
                    try j.key("hooks");
                    try j.w.writeAll("null");
                },
                .summary => |summary| {
                    try j.key("hooks");
                    try j.obj(.{
                        .enabled = summary.enabled,
                        .count = summary.count,
                        .trusted = summary.trusted,
                        .waiting = summary.waiting,
                        .changed = summary.changed,
                        .disabled = summary.disabled,
                        .problems = summary.problems.len,
                        .trust_refused = summary.trust_refused,
                    });
                },
            }
        }
        try j.endObj();
    }
};

/// One line of a read-only footer panel, such as `/status` and
/// `/permissions` open. Both texts are terminal-safe.
pub const PanelRow = struct {
    /// Empty for an entry of a list.
    label: []const u8,
    value: []const u8,
    /// An entry of the list the labeled row above it counts, drawn as a
    /// bullet under its value.
    item: bool = false,
};

pub const PermissionsSnapshot = struct {
    workspace_root: []const u8,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    rules: types.PermissionRuleSet = .{},
    runtime_grants_available: bool = true,
    /// The open saved session's remembered rules, which only the
    /// `/permissions` panel shows. `fx permissions` leaves it null.
    saved_rules: ?[]const SavedRule = null,
    /// The permission names of the MCP tools fx has listed, so a rule that
    /// names one is never taken for an older fx's name of a tool
    /// (`tool_names.ruleNamesOlderAlias`).
    mcp_permission_names: []const []const u8 = &.{},
    /// The names exact allow rules give that are an MCP tool's permission
    /// name and not its alias, so the allow no longer runs it and fx asks.
    mcp_permission_only_names: []const []const u8 = &.{},
    /// fx's tools, so a rule that names none of them gets a warning
    /// (`control_names.writeRuleWarning`); null leaves out only the warning
    /// that needs that list: a rule that names none of fx's tools.
    tools: ?tool_dispatch.Registry = null,
    /// The configured MCP servers' names, so the advice for an open rule
    /// written for a server names the other servers its tool rule covers.
    mcp_servers: []const []const u8 = &.{},

    pub const SavedRule = struct {
        /// What `/permissions revoke` takes.
        id: u64,
        decision: []const u8,
        /// The tool and arguments the rule matches, as it was remembered.
        identity: []const u8,
    };

    fn known(self: PermissionsSnapshot) control_names.Known {
        return .{ .tools = self.tools, .mcp_servers = self.mcp_servers };
    }

    pub fn render(self: PermissionsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll("[permissions] mode=");
        try w.writeAll(permissions.permissionModeDisplayLabel(self.mode));
        try w.writeByte('\n');
        try writePermissionRulesText(w, self.rules);
        for (self.rules.rules, 0..) |rule, index| {
            var named: std.Io.Writer.Allocating = .init(alloc);
            defer named.deinit();
            if (try control_names.writeRuleWarning(&named.writer, "the", rule, self.rules.rules[0..index], self.known())) {
                try w.writeAll("[permissions] warning: ");
                try w.writeAll(named.written());
                try w.writeByte('\n');
            } else if (self.namesOlderAlias(rule)) {
                try w.writeAll("[permissions] warning: ");
                try writeOlderAliasWarning(w, "the", rule);
                try w.writeByte('\n');
            } else if (self.allowsByPermissionOnly(rule)) {
                try w.writeAll("[permissions] warning: ");
                try writePermissionOnlyAllowWarning(w, "the", rule);
                try w.writeByte('\n');
            } else if (allowsLongWildcard(rule)) {
                try w.writeAll("[permissions] warning: ");
                try writeLongWildcardWarning(w, "the", rule);
                try w.writeByte('\n');
            }
        }
        if (self.grants.len == 0) {
            try w.writeAll("[permissions] session grants: (none)\n");
            return try out.toOwnedSlice();
        }

        try w.writeAll("[permissions] session grants:\n");
        for (self.grants) |grant| {
            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer alloc.free(display_target);
            // A target holds a path or a command the agent asked for.
            try w.writeAll(" - ");
            try writeSafe(w, grant.tool_name);
            try w.writeAll(" -> ");
            try writeSafe(w, display_target);
            try w.writeByte('\n');
        }

        return try out.toOwnedSlice();
    }

    /// The `/permissions` panel's rows, in order: the mode, each list with
    /// its count and entries, and how to change them. Everything is
    /// allocated with `alloc`, which should be an arena.
    pub fn panelRows(self: PermissionsSnapshot, alloc: Allocator) ![]PanelRow {
        var rows: std.ArrayList(PanelRow) = .empty;
        try rows.append(alloc, .{ .label = "Mode", .value = permissions.permissionModeDisplayLabel(self.mode) });
        try rows.append(alloc, .{ .label = "Configured rules", .value = try countText(alloc, self.rules.rules.len) });
        for (self.rules.rules) |rule| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
            "{s} {s} → {s}",
            .{ @tagName(rule.action), rule.permission, rule.pattern },
        )) });
        for (self.rules.rules, 0..) |rule, index| {
            var warning: std.Io.Writer.Allocating = .init(alloc);
            if (try control_names.writeRuleWarning(&warning.writer, "The", rule, self.rules.rules[0..index], self.known())) {
                // Said by `control_names`.
            } else if (self.namesOlderAlias(rule)) {
                try writeOlderAliasWarning(&warning.writer, "The", rule);
            } else if (self.allowsByPermissionOnly(rule)) {
                try writePermissionOnlyAllowWarning(&warning.writer, "The", rule);
            } else if (allowsLongWildcard(rule)) {
                try writeLongWildcardWarning(&warning.writer, "The", rule);
            } else continue;
            try rows.append(alloc, .{ .label = "Warning", .value = warning.written() });
        }
        try rows.append(alloc, .{ .label = "Session grants", .value = try countText(alloc, self.grants.len) });
        for (self.grants) |grant| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
            "{s} → {s}",
            .{ grant.tool_name, try displayGrantTarget(alloc, self.workspace_root, grant) },
        )) });
        if (self.saved_rules) |saved| {
            try rows.append(alloc, .{ .label = "Saved rules", .value = try countText(alloc, saved.len) });
            for (saved) |rule| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
                "{d} {s} {s}",
                .{ rule.id, rule.decision, rule.identity },
            )) });
        }
        try rows.append(alloc, .{ .label = "Change mode", .value = "/permissions ask, auto, full-access, or reset" });
        try rows.append(alloc, .{ .label = "Remember", .value = "/permissions remember allow|deny <tool-name> <arguments-json>" });
        try rows.append(alloc, .{ .label = "Revoke", .value = "/permissions revoke <rule-id>" });
        return rows.toOwnedSlice(alloc);
    }

    /// Whether a configured rule names one MCP tool the way only an older fx
    /// did (`writeOlderAliasWarning`); false for a rule with a pattern in its
    /// name.
    fn namesOlderAlias(self: PermissionsSnapshot, rule: types.PermissionRule) bool {
        if (std.mem.findScalar(u8, rule.permission, '*') != null) return false;
        return tool_names.ruleNamesOlderAlias(rule.permission, self.mcp_permission_names);
    }

    /// Whether a configured rule allows, by one exact name, an MCP tool's
    /// permission name that is not its alias (`mcp_permission_only_names`).
    fn allowsByPermissionOnly(self: PermissionsSnapshot, rule: types.PermissionRule) bool {
        if (rule.action != .allow) return false;
        for (self.mcp_permission_only_names) |name| if (std.mem.eql(u8, name, rule.permission)) return true;
        return false;
    }

    /// Whether a configured rule allows MCP tools by a wildcard that spells
    /// out more than a hashed alias keeps (`tool_names.wildcardMissesHashed`).
    fn allowsLongWildcard(rule: types.PermissionRule) bool {
        return rule.action == .allow and tool_names.wildcardMissesHashed(rule.permission);
    }

    pub fn renderJson(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("permissions"),
            .mode = permissionModeLabel(self.mode),
            .grant_count = self.grants.len,
            .grant_scope = strVal("session"),
            .runtime_grants_available = self.runtime_grants_available,
            .rules_scope = strVal("persistent_config"),
        });
        try j.key("rules");
        try writePermissionRulesJson(j.w, self.rules);
        try j.beginArrayField("grants");
        for (self.grants, 0..) |grant, i| {
            if (i > 0) try j.w.writeByte(',');
            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer alloc.free(display_target);
            try j.obj(.{
                .tool_name = grant.tool_name,
                .target_path = grant.target_path,
                .display_target = display_target,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

/// What fx offers for one listed model: the same efforts and speed lanes a session on that model
/// exposes. `efforts` excludes `auto`, which every model accepts.
pub const ModelDetail = struct {
    name: ?[]const u8 = null,
    efforts: model_capabilities.ReasoningEffortOptions = .{},
    fast: bool = false,
    ultrafast: bool = false,
};

/// Another connection and the models it declares. fx sends no request to it.
pub const ConnectionModels = struct {
    name: []const u8,
    /// The mod that declared the connection; null for settings.json.
    mod_name: ?[]const u8,
    ids: []const []const u8,
};

pub const ModelListSnapshot = struct {
    ids: []const []const u8,
    /// One per id when the provider's catalog describes its models; empty otherwise.
    details: []const ModelDetail = &.{},
    provider: model_provider.ProviderId = .gateway,
    limit: ?usize = null,
    private_models_hidden: bool = false,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    /// Every connection except the active one, in definition order.
    connections: []const ConnectionModels = &.{},

    pub fn render(self: ModelListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    /// Ids and names come from catalogs and settings, so their escapes show
    /// as text (R4.6); the JSON keeps them as they are.
    pub fn renderText(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        if (self.connections.len == 0) return self.renderActiveText(alloc);

        const active = try self.renderActiveText(alloc);
        defer alloc.free(active);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll(active);
        for (self.connections) |connection| try writeConnectionText(&out.writer, connection);
        try out.writer.writeAll("[models] use one with fx provider <name> or /provider\n");
        return try out.toOwnedSlice();
    }

    fn writeConnectionText(w: *std.Io.Writer, connection: ConnectionModels) !void {
        try w.writeAll("[models] ");
        try writeSafe(w, connection.name);
        if (connection.mod_name) |mod| {
            try w.writeAll(" (mod ");
            try writeSafe(w, mod);
            try w.writeAll("): ");
        } else {
            try w.writeAll(" (settings): ");
        }
        if (connection.ids.len == 0) {
            try w.writeAll("no models declared\n");
        } else {
            try writeDecU64(w, connection.ids.len);
            try w.writeAll(" declared\n");
        }
        for (connection.ids) |id| {
            try w.writeAll(" - ");
            try writeSafe(w, id);
            try w.writeByte('\n');
        }
    }

    fn renderActiveText(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        return self.renderActiveLines(alloc, "[models] ", true);
    }

    pub fn renderInteractiveBody(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        return self.renderActiveLines(alloc, "", false);
    }

    noinline fn renderActiveLines(self: ModelListSnapshot, alloc: Allocator, prefix: []const u8, trailing_newline: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        if (self.ids.len == 0) {
            try w.writeAll(prefix);
            try w.writeAll("no models returned by ");
            try writeSafe(w, self.emptyCatalogProviderName());
            if (self.catalogExplanation()) |explanation| {
                try w.writeByte('\n');
                try w.writeAll(prefix);
                try w.writeAll(explanation);
            }
            if (trailing_newline) try w.writeByte('\n');
            return try out.toOwnedSlice();
        }

        try w.writeAll(prefix);
        try writeDecU64(w, self.ids.len);
        try w.writeAll(" available");
        const shown = self.shownCount();
        for (self.ids[0..shown]) |id| {
            try w.writeAll("\n - ");
            try writeSafe(w, id);
            if (self.provider != .gateway) {
                try w.writeAll(" · ");
                try writeSafe(w, providerDisplayName(&self.provider));
            }
        }
        if (self.ids.len > shown) {
            try w.writeAll("\n ... and ");
            try writeDecU64(w, self.ids.len - shown);
            try w.writeAll(" more");
        }
        if (self.catalogExplanation()) |explanation| {
            try w.writeByte('\n');
            try w.writeAll(prefix);
            try w.writeAll(explanation);
        }
        if (trailing_newline) try w.writeByte('\n');
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const shown = self.shownCount();
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("models"),
            .count = self.ids.len,
            .shown_count = shown,
            .more_count = self.ids.len - shown,
            .private_models_hidden = self.private_models_hidden,
            .ids = self.ids[0..shown],
        });
        const has_details = self.ids.len > 0 and self.details.len == self.ids.len;
        if (self.provider != .gateway or has_details) {
            try j.beginArrayField("models");
            for (self.ids[0..shown], 0..) |id, i| {
                if (i > 0) try j.w.writeByte(',');
                try j.beginObj();
                try j.fields(.{
                    .id = id,
                    .source = omitStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
                });
                if (has_details) try writeModelDetailJson(&j, &self.details[i]);
                try j.endObj();
            }
            try j.endArray();
        }
        if (self.connections.len > 0) try writeConnectionsJson(&j, self.connections);
        try j.endObj();
        return try out.toOwnedSlice();
    }

    noinline fn writeConnectionsJson(j: *JsonOut, connections: []const ConnectionModels) !void {
        try j.beginArrayField("connections");
        for (connections, 0..) |connection, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{
                .name = connection.name,
                .source = strVal(if (connection.mod_name == null) "settings" else "mod"),
                .mod = connection.mod_name,
                .ids = connection.ids,
            });
        }
        try j.endArray();
    }

    noinline fn writeModelDetailJson(j: *JsonOut, detail: *const ModelDetail) !void {
        try j.fields(.{ .name = omitStr(detail.name) });
        try j.beginArrayField("efforts");
        for (detail.efforts.slice(), 0..) |effort, i| {
            if (i > 0) try j.w.writeByte(',');
            try text_utils.writeJsonCompact(effort.label(), j.w);
        }
        try j.endArray();
        try j.fields(.{
            .fast = detail.fast,
            .ultrafast = detail.ultrafast,
        });
    }

    fn shownCount(self: ModelListSnapshot) usize {
        return if (self.limit) |value| @min(self.ids.len, value) else self.ids.len;
    }

    fn emptyCatalogProviderName(self: ModelListSnapshot) []const u8 {
        return switch (self.provider) {
            .gateway => "gateway",
            .codex => provider_catalog.label(.codex),
            .grok => provider_catalog.label(.grok),
            .google => provider_catalog.label(.google),
            .configured => "configured provider",
        };
    }

    fn catalogExplanation(self: ModelListSnapshot) ?[]const u8 {
        if (self.provider == .configured) return "Models from settings and, with fetch_models, the server; explicit model IDs need no catalog.";
        if (!self.private_models_hidden) return null;
        const reason = self.public_only_reason orelse return "Using the public model catalog.";
        return switch (reason) {
            .no_credential => "Using the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.",
            .fx_login_team_required => "Choose a Vercel team to load its private models.",
            .fx_login_refresh_required => "Vercel sign-in must refresh before team-private models can load.",
            .credential_refresh_required => "The selected sign-in must refresh before authenticated models can load.",
            .credential_refresh_failed => "Vercel sign-in refresh failed; using the public model catalog.",
            .authenticated_credential_rejected => "Your Gateway credential was rejected; using the public model catalog.",
            .chatgpt_subscription => "Codex models require an authenticated Codex catalog.",
            .grok_subscription => "Grok models require an authenticated Grok catalog.",
        };
    }
};

/// How `fx sessions` and `fx sessions --live` print their text: color and
/// width for a terminal, and the clock and home folder rows read from.
pub const ListStyle = session_list_text.Style;

pub const SessionListSnapshot = struct {
    sessions: []const session_store.SessionSummary,
    has_more: bool = false,
    next_cursor: ?[]const u8 = null,
    skipped_invalid: usize = 0,
    all_workspaces: bool = false,
    style: ListStyle = .{},

    pub fn render(self: SessionListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try session_list_text.writeSaved(&out.writer, alloc, .{
            .sessions = self.sessions,
            .has_more = self.has_more,
            .next_cursor = self.next_cursor,
            .skipped_invalid = self.skipped_invalid,
            .all_workspaces = self.all_workspaces,
        }, self.style);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        if (self.sessions.len == 0 and self.skipped_invalid == 0) {
            return alloc.dupe(u8, "{\"kind\":\"sessions\",\"count\":0,\"sessions\":[]}");
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("sessions"),
            .count = self.sessions.len,
            .skipped_invalid = nzU64(self.skipped_invalid),
            .has_more = trueOnly(self.has_more),
            .next_cursor = omitStr(if (self.has_more) self.next_cursor orelse "" else null),
        });
        try j.beginArrayField("sessions");
        for (self.sessions, 0..) |entry, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.beginObj();
            try writeSessionSummaryFields(&j, entry);
            try j.endObj();
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const SessionSummarySnapshot = struct {
    summary: session_store.SessionSummary,

    pub fn render(self: SessionSummarySnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    /// The id and the language come from the saved session's file.
    pub fn renderText(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("[session] ");
        try writeSafe(&out.writer, self.summary.id);
        try out.writer.writeByte('\n');
        try writeKv(&out.writer, alloc, "", ": ", .{
            .created_at_ms = self.summary.created_at_ms,
            .updated_at_ms = self.summary.updated_at_ms,
            .language = safeStr(self.summary.conversation_language.view()),
            .history_len = self.summary.history_len,
        });
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("session_summary") });
        try writeSessionSummaryFields(&j, self.summary);
        try j.endObj();
        return out.toOwnedSlice();
    }
};

noinline fn writeSessionSummaryFields(j: *JsonOut, summary: session_store.SessionSummary) !void {
    try j.fields(.{
        .id = summary.id,
        .title = summary.title orelse session_display_metadata.fallback_title,
        .preview = summary.preview,
        .workspace_root = summary.workspace_root,
        .origin_workspace_root = summary.origin_workspace_root,
        .created_at_ms = summary.created_at_ms,
        .updated_at_ms = summary.updated_at_ms,
        .history_len = summary.history_len,
        .conversation_language = summary.conversation_language.view(),
    });
}

pub const SessionDetailSnapshot = struct {
    state: session_codec.DurableSessionState,
    /// `--tail`: only the last this many turns, each under its own number.
    tail: ?usize = null,
    /// The `<id>/<agent>` a subagent was read by.
    address: ?[]const u8 = null,

    /// Index of the first turn shown: the last `tail` of them, or all.
    fn firstShown(self: SessionDetailSnapshot) usize {
        const count = self.tail orelse return 0;
        return self.state.history.len - @min(count, self.state.history.len);
    }

    pub fn render(self: SessionDetailSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        const state = self.state;
        const first = self.firstShown();
        // The id comes from the saved file and the address from the command line.
        try w.writeAll("[session] ");
        try writeSafe(w, state.id);
        try w.writeByte('\n');
        try writeKv(w, alloc, "", ": ", .{
            .address = omitSafeStr(self.address),
            .created_at_ms = state.created_at_ms,
            .updated_at_ms = state.updated_at_ms,
            .language = safeStr(state.conversation_language.view()),
            .history_len = state.history.len,
            .first_turn = optU64Omit(if (self.tail != null) first + 1 else null),
        });

        if (state.history.len == 0) {
            try w.writeAll("\n(no history yet)\n");
            return try out.toOwnedSlice();
        }

        for (state.history[first..], first..) |turn, i| {
            try w.writeAll("\n[turn ");
            try writeDecU64(w, i + 1);
            try w.writeAll("]\n");
            try writeSessionHistoryTurnText(w, alloc, turn);
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const state = self.state;
        const first = self.firstShown();
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("session_detail"),
            .id = state.id,
            .address = omitStr(self.address),
            .created_at_ms = state.created_at_ms,
            .updated_at_ms = state.updated_at_ms,
            .history_len = state.history.len,
            .first_turn = optU64Omit(if (self.tail != null) first + 1 else null),
            .conversation_language = state.conversation_language.view(),
        });
        try j.beginArrayField("history");
        for (state.history[first..], 0..) |turn, i| {
            if (i > 0) try j.w.writeByte(',');
            try writeSessionHistoryTurnJson(j.w, turn);
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

test "--tail keeps the last turns under their own numbers for every length and count" {
    // Seeded, so a failure names its case and replays.
    var prng = std.Random.DefaultPrng.init(0x7a11);
    const random = prng.random();
    var summary_text = "summary".*;
    var history: [40]types.HistoryTurn = undefined;
    for (&history, 0..) |*turn, i| turn.* = .{ .compacted_summary = .{ .summary = &summary_text, .removed_turn_count = i, .compaction_count = i } };
    var model = "m".*;
    for (0..2000) |_| {
        const len = random.uintAtMost(usize, history.len);
        const tail: ?usize = if (random.boolean()) null else 1 + random.uintAtMost(usize, 1000 - 1);
        const state: session_codec.DurableSessionState = .{
            .id = @constCast("abc"),
            .origin_workspace_root = @constCast("/Users/example/w"),
            .workspace_root = @constCast("/Users/example/w"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.default(),
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .history = history[0..len],
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        };
        const snapshot: SessionDetailSnapshot = .{ .state = state, .tail = tail };
        const first = snapshot.firstShown();
        const shown = len - first;
        if (tail) |count| {
            try std.testing.expectEqual(@min(count, len), shown);
        } else {
            try std.testing.expectEqual(@as(usize, 0), first);
        }
        const text = try snapshot.renderText(std.testing.allocator);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqual(shown, std.mem.count(u8, text, "\n[turn "));
        if (shown > 0) {
            var buf: [32]u8 = undefined;
            try std.testing.expect(std.mem.find(u8, text, try std.mem.print(&buf, "\n[turn {d}]\n", .{first + 1})) != null);
            try std.testing.expect(std.mem.find(u8, text, try std.mem.print(&buf, "\n[turn {d}]\n", .{len})) != null);
        }
        const json = try snapshot.renderJson(std.testing.allocator);
        defer std.testing.allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(len)), parsed.value.object.get("history_len").?.integer);
        try std.testing.expectEqual(shown, parsed.value.object.get("history").?.array.items.len);
        try std.testing.expectEqual(tail != null, parsed.value.object.get("first_turn") != null);
    }
}

test "session detail text shows saved control bytes as escapes and keeps lines and tabs" {
    const alloc = std.testing.allocator;
    var user_text = "ask \x1b]0;owned\x07\r\nline two\ttab".*;
    var assistant_text = "answer \x1b[2J".*;
    var step_text = "step \x9b".*;
    var call_id = "call\x1b".*;
    var tool_name = "shell\x07".*;
    var output = "out \xc2\x9b2J".*;
    var path = "dir/\x1b[31mname".*;
    var calls = [_]types.ToolCall{.{ .id = &call_id, .name = &tool_name, .arguments_json = "{\"x\":\"\x1b\"}" }};
    var results = [_]types.PersistedToolResult{.{ .tool_call_id = &call_id, .tool_name = &tool_name, .status = .success, .output = &output, .output_bytes = output.len, .stored_output_bytes = output.len }};
    var steps = [_]types.ToolExecutionStep{.{ .assistant = &step_text, .tool_calls = &calls, .tool_results = &results }};
    var files = [_]types.FileEvidence{.{ .path = &path, .tool_call_id = &call_id, .tool_name = &tool_name }};
    var completed = [_][]u8{&tool_name};
    var history = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = &user_text }, .assistant = &assistant_text, .execution = .{ .tool_steps = &steps, .files = &files } } },
        .{ .interrupted = .{ .user = .{ .text = &user_text }, .tool_call = calls[0], .completed_tool_names = &completed } },
    };
    var model = "m".*;
    const snapshot: SessionDetailSnapshot = .{ .state = .{
        .id = @constCast("abc\u{009b}31m\u{202e}"),
        .origin_workspace_root = @constCast("/Users/example/w"),
        .workspace_root = @constCast("/Users/example/w"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = types.ConversationLanguage.default(),
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .history = &history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    }, .tail = 1, .address = "abc/\x1b]0;t\x07agent" };
    for ([_]SessionDetailSnapshot{ snapshot, .{ .state = snapshot.state } }) |shown| {
        const text = try shown.renderText(alloc);
        defer alloc.free(text);
        try std.testing.expect(text_utils.isTerminalSafeText(text));
        try std.testing.expect(std.mem.startsWith(u8, text, "[session] abc\\u{009b}31m\\u{202e}\n"));
        if (shown.address != null) try std.testing.expect(std.mem.find(u8, text, "\naddress: abc/\\x1b]0;t\\x07agent\n") != null);
        // Lines and tabs stay, and a CRLF ends a line.
        try std.testing.expect(std.mem.find(u8, text, "ask \\x1b]0;owned\\x07\nline two\ttab\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "tool_name: shell\\x07\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "completed_tools: shell\\x07\n") != null);
    }
    const whole = try (SessionDetailSnapshot{ .state = snapshot.state }).renderText(alloc);
    defer alloc.free(whole);
    for ([_][]const u8{ "answer \\x1b[2J\n", "step \\x9b\n", "tool_call: call\\x1b shell\\x07\n", "tool_result: call\\x1b shell\\x07 success\noutput:\nout \\u{009b}2J\n", "dir/\\x1b[31mname\n" }) |expected| {
        try std.testing.expect(std.mem.find(u8, whole, expected) != null);
    }
}

/// `fx sessions --live`: each session an fx process has open now, with its
/// subagents, nested under the subagent that started them.
pub const LiveSessionListSnapshot = struct {
    sessions: []const session_store.LiveSession,
    all_workspaces: bool = false,
    style: ListStyle = .{},

    pub fn render(self: LiveSessionListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: LiveSessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try session_list_text.writeLive(&out.writer, alloc, self.sessions, self.all_workspaces, self.style);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: LiveSessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("{{\"kind\":\"live_sessions\",\"count\":{d},\"sessions\":[", .{self.sessions.len});
        for (self.sessions, 0..) |entry, i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(entry.summary.id, &out.writer);
            try out.writer.writeAll(",\"title\":");
            try text_utils.writeJsonCompact(entry.summary.title orelse session_display_metadata.fallback_title, &out.writer);
            try out.writer.writeAll(",\"workspace_root\":");
            try text_utils.writeJsonCompact(entry.summary.workspace_root, &out.writer);
            try out.writer.writeAll(",\"saved_model\":");
            try text_utils.writeJsonCompact(entry.saved_model, &out.writer);
            try out.writer.print(",\"state\":\"{s}\",\"pid\":", .{@tagName(entry.state)});
            try text_utils.writeJsonCompact(entry.pid, &out.writer);
            try out.writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"agents\":", .{ entry.summary.created_at_ms, entry.summary.updated_at_ms });
            try writeLiveAgentsJson(&out.writer, entry.agents);
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

fn writeLiveAgentsJson(writer: *std.Io.Writer, agents: []const session_store.LiveAgent) !void {
    try writer.writeByte('[');
    for (agents, 0..) |agent, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(agent.name, writer);
        try writer.writeAll(",\"address\":");
        try text_utils.writeJsonCompact(agent.address, writer);
        try writer.writeAll(",\"id\":");
        try text_utils.writeJsonCompact(agent.id, writer);
        try writer.print(",\"state\":\"{s}\",\"agents\":", .{@tagName(agent.state)});
        try writeLiveAgentsJson(writer, agent.agents);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

test "a live listing prints each subagent under the one that started it, and escapes titles" {
    const helper: session_store.LiveAgent = .{ .name = "helper", .address = "abc/lead/helper", .id = "h1", .state = .working, .agents = &.{} };
    const lead: session_store.LiveAgent = .{ .name = "lead", .address = "abc/lead", .id = "l1", .state = .idle, .agents = &.{helper} };
    const sessions = [_]session_store.LiveSession{.{
        .summary = .{ .id = @constCast("abc"), .title = @constCast("Fix \x1b[31mred"), .workspace_root = @constCast("/Users/example/w"), .created_at_ms = 1, .updated_at_ms = 2, .conversation_language = types.ConversationLanguage.default(), .history_len = 0 },
        .saved_model = "openai/gpt-5",
        .state = .working,
        .agents = &.{lead},
        .pid = 4242,
    }};
    const no_pid = [_]session_store.LiveSession{.{
        .summary = .{ .id = @constCast("def"), .created_at_ms = 3, .updated_at_ms = 4, .conversation_language = types.ConversationLanguage.default(), .history_len = 0 },
        .saved_model = null,
        .state = .idle,
        .agents = &.{},
        .pid = null,
    }};
    const text = try (LiveSessionListSnapshot{ .sessions = &sessions, .all_workspaces = true }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "1 live session in all workspaces  ·  1 working\nModel openai/gpt-5\n\n"));
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, text, "\nFix \\x1b[31mred  working  just now  abc         /Users/example/w\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "\n└─ lead          idle\n   └─ helper     working\n") != null);
    const json = try (LiveSessionListSnapshot{ .sessions = &sessions }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"agents\":[{\"name\":\"lead\",\"address\":\"abc/lead\",\"id\":\"l1\",\"state\":\"idle\",\"agents\":[{\"name\":\"helper\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"state\":\"working\",\"pid\":4242,\"created_at_ms\":1,") != null);
    const no_pid_json = try (LiveSessionListSnapshot{ .sessions = &no_pid }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(no_pid_json);
    try std.testing.expect(std.mem.find(u8, no_pid_json, "\"state\":\"idle\",\"pid\":null,\"created_at_ms\":3,") != null);
    const empty = try (LiveSessionListSnapshot{ .sessions = &.{} }).render(std.testing.allocator, .json);
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("{\"kind\":\"live_sessions\",\"count\":0,\"sessions\":[]}", empty);
}

pub const SessionRecoverySnapshot = struct {
    result: session_store.SessionRecoveryResult,

    pub fn render(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const recovered_id = text_utils.terminalSafe(result.recovered_session_id);
        try out.writer.print("[session recovery] copied {f} to {f}\nhistory_turns: {d}\n", .{
            text_utils.terminalSafe(result.source_session_id),
            recovered_id,
            result.history_len,
        });
        if (result.status == .recovered_with_unverified_artifacts) {
            try out.writer.writeAll("warning: legacy command artifacts could not be authenticated\n");
        }
        if (result.permission_rules_dropped) {
            try out.writer.writeAll("warning: saved permission rules could not be read and were not copied\n");
        }
        try out.writer.print("resume: fx --resume {f}\n", .{recovered_id});
        return try out.toOwnedSlice();
    }

    pub fn renderJson(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll(
            "{\"kind\":\"session_recovery\",\"source_id\":",
        );
        try text_utils.writeJsonCompact(
            self.result.source_session_id,
            &out.writer,
        );
        try out.writer.writeAll(",\"recovered_id\":");
        try text_utils.writeJsonCompact(
            self.result.recovered_session_id,
            &out.writer,
        );
        try out.writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(
            @tagName(self.result.status),
            &out.writer,
        );
        try out.writer.print(
            ",\"history_turns\":{d},\"permission_rules_dropped\":{}",
            .{ self.result.history_len, self.result.permission_rules_dropped },
        );
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

pub const SessionForkSnapshot = struct {
    result: session_store.SessionForkResult,

    pub fn render(
        self: SessionForkSnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(
        self: SessionForkSnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const fork_id = text_utils.terminalSafe(result.fork_session_id);
        try out.writer.print("[session fork] copied {f} to {f}\nhistory_turns: {d}\n", .{
            text_utils.terminalSafe(result.source_session_id),
            fork_id,
            result.history_len,
        });
        if (result.copied_agents > 0) {
            try out.writer.print("copied_agents: {d}\n", .{result.copied_agents});
        }
        if (!result.files_complete) {
            try out.writer.writeAll("warning: some side files could not be copied\n");
        }
        try out.writer.print("resume: fx --resume {f}\n", .{fork_id});
        return try out.toOwnedSlice();
    }

    pub fn renderJson(
        self: SessionForkSnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"kind\":\"session_fork\",\"source_id\":");
        try text_utils.writeJsonCompact(result.source_session_id, &out.writer);
        try out.writer.writeAll(",\"fork_id\":");
        try text_utils.writeJsonCompact(result.fork_session_id, &out.writer);
        try out.writer.writeAll(",\"workspace_root\":");
        try text_utils.writeJsonCompact(result.workspace_root, &out.writer);
        try out.writer.print(
            ",\"history_turns\":{d},\"copied_agents\":{d},\"files_complete\":{}}}",
            .{ result.history_len, result.copied_agents, result.files_complete },
        );
        return try out.toOwnedSlice();
    }
};

/// What `fx sessions convert` did (D61): counts, then one line per session
/// it skipped.
pub const SessionConvertSnapshot = struct {
    converted: usize,
    busy: usize,
    unreadable: usize,
    skipped: []const Skipped,
    /// Each file a converted session was converted without, which its
    /// earlier folder keeps.
    left_out: []const LeftOut = &.{},
    /// Each subagent an older fx saved that no conversion takes, kept as it
    /// is, with why no fx opens it.
    kept: []const Kept = &.{},

    pub const Kept = struct {
        id: []const u8,
        reason: []const u8,
    };

    pub const Skipped = struct {
        id: []const u8,
        /// `SessionBusy` or `InvalidSessionFormat`.
        code: []const u8,
        /// The file and the reason, for an unreadable session.
        reason: ?[]const u8,
    };

    pub const LeftOut = struct {
        /// The converted session.
        id: []const u8,
        /// The session that kept the file: `id`, or one of its subagents.
        member: []const u8,
        file: []const u8,
        /// `too_large`, a side file over `limit`, which is `bytes` long; or
        /// `not_regular`, `unreadable` or `too_deep`, hosted terminal state
        /// the copy can't take.
        cause: []const u8,
        /// Why, as a clause.
        reason: []const u8,
        bytes: u64,
        limit: u64,
    };

    pub fn render(self: SessionConvertSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: SessionConvertSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("converted {d}, busy {d}, unreadable {d}\n", .{ self.converted, self.busy, self.unreadable });
        // Ids, file names, and reasons come from v1 session folders, which
        // are outside text: each field shows as one terminal-safe line (R4.6).
        const safe = text_utils.terminalSafeTextLine;
        for (self.skipped) |skipped| {
            if (skipped.reason) |reason| {
                try out.writer.print("{f}: unreadable: {f}\n", .{ safe(skipped.id), safe(reason) });
            } else if (std.mem.eql(u8, skipped.code, "SessionBusy")) {
                try out.writer.print("{f}: busy, open in another fx\n", .{safe(skipped.id)});
            } else try out.writer.print("{f}: unreadable\n", .{safe(skipped.id)});
        }
        for (self.left_out) |left| {
            try out.writer.print("{f}: converted without {f}", .{ safe(left.id), safe(left.file) });
            if (!std.mem.eql(u8, left.member, left.id)) try out.writer.print(" of its subagent {f}", .{safe(left.member)});
            try out.writer.print(" because {f}; ~/.fx/sessions/{f} keeps it\n", .{ safe(left.reason), safe(left.member) });
        }
        for (self.kept) |kept| try out.writer.print("{f}: kept as it is: {f}\n", .{ safe(kept.id), safe(kept.reason) });
        return out.toOwnedSlice();
    }

    fn renderJson(self: SessionConvertSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("{{\"kind\":\"sessions_convert\",\"converted\":{d},\"busy\":{d},\"unreadable\":{d}", .{ self.converted, self.busy, self.unreadable });
        // A skip fails the command; its error names the first one.
        if (self.skipped.len > 0) {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(self.skipped[0].code, &out.writer);
        }
        try out.writer.writeAll(",\"skipped\":[");
        for (self.skipped, 0..) |skipped, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(skipped.id, &out.writer);
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(skipped.code, &out.writer);
            if (skipped.reason) |reason| {
                try out.writer.writeAll(",\"reason\":");
                try text_utils.writeJsonCompact(reason, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("],\"left_out\":[");
        for (self.left_out, 0..) |left, index| {
            if (index > 0) try out.writer.writeByte(',');
            try text_utils.writeJsonCompact(left, &out.writer);
        }
        try out.writer.writeAll("],\"kept\":");
        try text_utils.writeJsonCompact(self.kept, &out.writer);
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }
};

test "fx sessions convert shows a v1 file name's escape bytes as text, and JSON keeps the name" {
    const alloc = std.testing.allocator;
    const file = "terminal/bad\x1b[31m\x1b]999;owned\x07\nroot: converted without forged \u{1f469}\u{200d}\u{1f4bb}";
    const snapshot: SessionConvertSnapshot = .{ .converted = 1, .busy = 0, .unreadable = 1, .skipped = &.{
        .{ .id = "img", .code = "InvalidSessionFormat", .reason = "images/bad\x1b[31mimg.png can't be read (DurablePathUnsafe)" },
    }, .left_out = &.{
        .{ .id = "root", .member = "root", .file = file, .cause = "not_regular", .reason = "it is not a file or folder", .bytes = 0, .limit = 512 },
    }, .kept = &.{
        .{ .id = "kid", .reason = "fx converted it already without bad\x1b[2Jname, so this folder keeps it" },
    } };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x07) == null);
    // A line break in a name cannot start a line of its own.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.find(u8, text, "root: converted without terminal/bad\\x1b[31m\\x1b]999;owned\\x07\\x0aroot: converted without forged \u{1f469}\u{200d}\u{1f4bb} because") != null);
    try std.testing.expect(std.mem.find(u8, text, "img: unreadable: images/bad\\x1b[31mimg.png can't be read") != null);
    try std.testing.expect(std.mem.find(u8, text, "kid: kept as it is: fx converted it already without bad\\x1b[2Jname") != null);

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expect(std.mem.findScalar(u8, json, 0x1b) == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const left = parsed.value.object.get("left_out").?.array.items[0].object;
    try std.testing.expectEqualStrings(file, left.get("file").?.string);
}

test "fx sessions convert names each file it left out, in text and JSON" {
    const alloc = std.testing.allocator;
    const snapshot: SessionConvertSnapshot = .{ .converted = 1, .busy = 0, .unreadable = 0, .skipped = &.{}, .left_out = &.{
        .{ .id = "root", .member = "root", .file = "logs/commands/replay.bin", .cause = "too_large", .reason = "it is 600 bytes, more than the 512 the new store keeps in one file", .bytes = 600, .limit = 512 },
        .{ .id = "root", .member = "kid", .file = "tool-results/big.txt", .cause = "too_large", .reason = "it is 700 bytes, more than the 512 the new store keeps in one file", .bytes = 700, .limit = 512 },
        .{ .id = "root", .member = "root", .file = "terminal/state/link", .cause = "not_regular", .reason = "it is not a file or folder", .bytes = 0, .limit = 512 },
    } };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "converted 1, busy 0, unreadable 0\n" ++
            "root: converted without logs/commands/replay.bin because it is 600 bytes, more than the 512 the new store keeps in one file; ~/.fx/sessions/root keeps it\n" ++
            "root: converted without tool-results/big.txt of its subagent kid because it is 700 bytes, more than the 512 the new store keeps in one file; ~/.fx/sessions/kid keeps it\n" ++
            "root: converted without terminal/state/link because it is not a file or folder; ~/.fx/sessions/root keeps it\n",
        text,
    );
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions_convert\",\"converted\":1,\"busy\":0,\"unreadable\":0,\"skipped\":[],\"left_out\":[" ++
            "{\"id\":\"root\",\"member\":\"root\",\"file\":\"logs/commands/replay.bin\",\"cause\":\"too_large\",\"reason\":\"it is 600 bytes, more than the 512 the new store keeps in one file\",\"bytes\":600,\"limit\":512}," ++
            "{\"id\":\"root\",\"member\":\"kid\",\"file\":\"tool-results/big.txt\",\"cause\":\"too_large\",\"reason\":\"it is 700 bytes, more than the 512 the new store keeps in one file\",\"bytes\":700,\"limit\":512}," ++
            "{\"id\":\"root\",\"member\":\"root\",\"file\":\"terminal/state/link\",\"cause\":\"not_regular\",\"reason\":\"it is not a file or folder\",\"bytes\":0,\"limit\":512}],\"kept\":[]}",
        json,
    );
}

test "fx sessions convert renders its counts and each skip as text and JSON from one snapshot" {
    const alloc = std.testing.allocator;
    const snapshot: SessionConvertSnapshot = .{ .converted = 2, .busy = 1, .unreadable = 1, .skipped = &.{
        .{ .id = "held", .code = "SessionBusy", .reason = null },
        .{ .id = "torn", .code = "InvalidSessionFormat", .reason = "events.jsonl line 3 is not valid JSON" },
    } };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "converted 2, busy 1, unreadable 1\nheld: busy, open in another fx\ntorn: unreadable: events.jsonl line 3 is not valid JSON\n",
        text,
    );
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions_convert\",\"converted\":2,\"busy\":1,\"unreadable\":1,\"error\":\"SessionBusy\",\"skipped\":[{\"id\":\"held\",\"error\":\"SessionBusy\"},{\"id\":\"torn\",\"error\":\"InvalidSessionFormat\",\"reason\":\"events.jsonl line 3 is not valid JSON\"}],\"left_out\":[],\"kept\":[]}",
        json,
    );
}

test "fx sessions convert names each subagent it keeps as it is, in text and JSON (D88)" {
    const alloc = std.testing.allocator;
    const snapshot: SessionConvertSnapshot = .{ .converted = 1, .busy = 0, .unreadable = 0, .skipped = &.{}, .kept = &.{
        .{ .id = "grandchild", .reason = "it is a subagent of the earlier subagent child, which no fx opens" },
    } };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "converted 1, busy 0, unreadable 0\n" ++
            "grandchild: kept as it is: it is a subagent of the earlier subagent child, which no fx opens\n",
        text,
    );
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions_convert\",\"converted\":1,\"busy\":0,\"unreadable\":0,\"skipped\":[],\"left_out\":[]," ++
            "\"kept\":[{\"id\":\"grandchild\",\"reason\":\"it is a subagent of the earlier subagent child, which no fx opens\"}]}",
        json,
    );
}

pub const DoctorSnapshot = struct {
    /// The fx version that ran the checks.
    version: []const u8 = "",
    workspace_root: []const u8,
    model: []const u8,
    provider: model_provider.ProviderId = .gateway,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []const doctor_runtime.Check,
    mcp: ?McpLocalSnapshot = null,
    /// The areas this run checked.
    areas: doctor_runtime.Selection = .full,

    pub fn render(self: DoctorSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        return self.renderTextStyled(alloc, .{});
    }

    pub const TextStyle = struct {
        /// Colors the status marks, headings, and fixes; for a terminal
        /// that allows color.
        color: bool = false,
        /// The terminal's width. A long value, detail, or fix then wraps
        /// at a space and goes on under its own column, so the columns
        /// stay whole. Null, as for a pipe, writes each on one line.
        columns: ?usize = null,
    };

    /// The report a person reads: what doctor ran with, then each check
    /// under its group, then the totals.
    pub fn renderTextStyled(self: DoctorSnapshot, alloc: Allocator, style: TextStyle) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        const paint: DoctorPaint = .{ .color = style.color };

        try paint.begin(w, .bold);
        try w.writeAll("fx doctor");
        try paint.end(w);
        if (self.version.len > 0) {
            try w.writeAll("  ");
            try paint.begin(w, .dim);
            try w.writeAll("fx ");
            try writeTerminalSafe(w, alloc, self.version);
            try paint.end(w);
        }
        try w.writeAll("\n\n");

        try writeDoctorField(w, alloc, "Workspace", self.workspace_root, style.columns);
        // Each value is built whole first, so it wraps as one.
        var value: std.Io.Writer.Allocating = .init(alloc);
        defer value.deinit();
        const v = &value.writer;
        try v.writeAll(self.model);
        if (self.provider != .gateway) try v.print(" via {s}", .{providerDisplayName(&self.provider)});
        try writeDoctorField(w, alloc, "Model", value.written(), style.columns);
        value.clearRetainingCapacity();
        try v.writeAll(self.auth.activeSourceLabel());
        if (self.auth.team) |team| try v.print(" \u{00b7} team {s}", .{team});
        if (self.auth.expired) try v.writeAll(" \u{00b7} expired");
        try writeDoctorField(w, alloc, "Auth", value.written(), style.columns);
        try writeDoctorField(w, alloc, "Permissions", permissions.permissionModeDisplayLabel(self.permission_mode), style.columns);
        try writeDoctorFieldLabel(w, "Step limit");
        if (self.agent_step_limit == 0) try w.writeAll("none\n") else try w.print("{d}\n", .{self.agent_step_limit});
        if (self.mcp) |mcp| {
            value.clearRetainingCapacity();
            try v.print("{d} server{s}", .{ mcp.servers.len, if (mcp.servers.len == 1) "" else "s" });
            if (mcp.configuration_issues.len > 0) try v.print(" \u{00b7} {d} config issue{s}", .{ mcp.configuration_issues.len, if (mcp.configuration_issues.len == 1) "" else "s" });
            if (mcp.inspection_error) |error_name| try v.print(" \u{00b7} could not be read: {f}", .{error_words.named(error_name)});
            try writeDoctorField(w, alloc, "MCP", value.written(), style.columns);
        }

        for (std.enums.values(doctor_runtime.Area)) |area| {
            var shown = false;
            for (self.checks) |entry| {
                if (entry.name.area() != area) continue;
                // The header already names the workspace.
                if (entry.name == .workspace and entry.status == .ok) continue;
                if (!shown) {
                    try w.writeByte('\n');
                    try paint.begin(w, .bold);
                    try w.writeAll(area.heading());
                    try paint.end(w);
                    try w.writeByte('\n');
                    shown = true;
                }
                try w.writeAll("  ");
                try paint.begin(w, switch (entry.status) {
                    .ok => .green,
                    .warn => .yellow,
                    .fail => .red,
                });
                try w.writeAll(doctorStatusMark(entry.status));
                try paint.end(w);
                try w.writeByte(' ');
                try paint.begin(w, .dim);
                const name = @tagName(entry.name);
                try w.writeAll(name);
                try paint.end(w);
                try w.splatByteAll(' ', @max(1, doctor_name_width -| name.len));
                try writeDoctorWrapped(w, alloc, entry.detail, doctor_detail_column, style.columns);
                try w.writeByte('\n');
                if (entry.fix) |fix| {
                    try w.splatByteAll(' ', doctor_detail_column);
                    try paint.begin(w, .dim);
                    try w.writeAll("fix:");
                    try paint.end(w);
                    try w.writeByte(' ');
                    try writeDoctorWrapped(w, alloc, fix, doctor_fix_column, style.columns);
                    try w.writeByte('\n');
                }
            }
        }

        const counts = countDoctorChecks(self.checks);
        try w.writeByte('\n');
        try w.print("{d} ok \u{00b7} ", .{counts.ok});
        if (counts.warn > 0) try paint.begin(w, .yellow);
        try w.print("{d} warning{s}", .{ counts.warn, if (counts.warn == 1) "" else "s" });
        if (counts.warn > 0) try paint.end(w);
        try w.writeAll(" \u{00b7} ");
        if (counts.fail > 0) try paint.begin(w, .red);
        try w.print("{d} failure{s}", .{ counts.fail, if (counts.fail == 1) "" else "s" });
        if (counts.fail > 0) try paint.end(w);
        try w.writeByte('\n');

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: DoctorSnapshot, writer: *std.Io.Writer) !void {
        const counts = countDoctorChecks(self.checks);
        try writer.print(
            "{{\"kind\":\"doctor\",\"ok_count\":{d},\"warn_count\":{d},\"fail_count\":{d}",
            .{ counts.ok, counts.warn, counts.fail },
        );
        if (self.version.len > 0) {
            try writer.writeAll(",\"version\":");
            try text_utils.writeJsonCompact(self.version, writer);
        }
        try writer.writeAll(",\"workspace\":");
        try text_utils.writeJsonCompact(self.workspace_root, writer);
        try writer.writeAll(",\"model\":");
        try text_utils.writeJsonCompact(self.model, writer);
        if (self.provider != .gateway) {
            try writer.writeAll(",\"model_source\":");
            try text_utils.writeJsonCompact(providerDisplayName(&self.provider), writer);
        }
        try writer.writeAll(",\"auth\":");
        try text_utils.writeJsonCompact(self.auth.activeSourceLabel(), writer);
        try writer.print(",\"auth_refreshable\":{}", .{self.auth.refreshable()});
        if (self.auth.expired) try writer.writeAll(",\"auth_expired\":true");
        if (self.auth.team) |team| {
            try writer.writeAll(",\"team\":");
            try text_utils.writeJsonCompact(team, writer);
        }
        try writer.writeAll(",\"permission_mode\":");
        try text_utils.writeJsonCompact(permissionModeLabel(self.permission_mode), writer);
        try writer.print(",\"agent_step_limit\":{d},\"areas\":[", .{self.agent_step_limit});
        var first_area = true;
        for (std.enums.values(doctor_runtime.Area)) |area| {
            if (!self.areas.contains(area)) continue;
            if (!first_area) try writer.writeByte(',');
            first_area = false;
            try text_utils.writeJsonCompact(@tagName(area), writer);
        }
        try writer.writeAll("],\"checks\":[");

        for (self.checks, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try text_utils.writeJsonCompact(@tagName(entry.name), writer);
            try writer.writeAll(",\"area\":");
            try text_utils.writeJsonCompact(@tagName(entry.name.area()), writer);
            try writer.writeAll(",\"status\":");
            try text_utils.writeJsonCompact(checkStatusLabel(entry.status), writer);
            try writer.writeAll(",\"detail\":");
            try text_utils.writeJsonCompact(entry.detail, writer);
            if (entry.fix) |fix| {
                try writer.writeAll(",\"fix\":");
                try text_utils.writeJsonCompact(fix, writer);
            }
            try writer.writeByte('}');
        }

        try writer.writeByte(']');
        if (self.mcp) |mcp| {
            try writer.writeAll(",\"mcp\":");
            try mcp.writeJson(writer);
        }
        try writer.writeByte('}');
    }
};

/// The usage error of a `fx doctor` that names nothing to check: the problem,
/// then every area with what it checks and what it reaches, so a person or a
/// model can pick. It exits 2 and checks nothing.
pub const DoctorAreaUsageSnapshot = struct {
    /// The word that names no area, from the command line; null when no area
    /// was named at all.
    unknown: ?[]const u8 = null,
    /// True when `unknown` was passed as a flag (such as `--install`) matching an area.
    unknown_is_flag: bool = false,
    /// The area closest to `unknown`, if one is close.
    suggestion: ?doctor_runtime.Area = null,
    /// Shared probe deadline in milliseconds.
    deadline_ms: i64 = doctor_runtime.default_deadline_ms,
    /// Configured MCP server count when the local MCP config was readable.
    mcp_servers: ?usize = null,

    const Area = doctor_runtime.Area;
    const example = "fx doctor mcp sessions";
    const name_width = blk: {
        var widest: usize = 0;
        for (std.enums.values(Area)) |area| widest = @max(widest, @tagName(area).len);
        break :blk widest + 3;
    };
    const summary_width = blk: {
        var widest: usize = 0;
        for (std.enums.values(Area)) |area| widest = @max(widest, area.summary().len);
        break :blk widest + 3;
    };

    pub fn code(self: DoctorAreaUsageSnapshot) []const u8 {
        if (self.unknown == null) return "DoctorAreaMissing";
        return if (self.unknown_is_flag) "DoctorAreaFlag" else "DoctorAreaUnknown";
    }

    fn writeProblem(self: DoctorAreaUsageSnapshot, w: *std.Io.Writer, alloc: Allocator, terminal_safe: bool) !void {
        const word = self.unknown orelse return w.writeAll("name what to check, or use --all");
        try w.writeAll(if (self.unknown_is_flag) "unknown flag " else "unknown area ");
        if (terminal_safe) try writeTerminalSafe(w, alloc, word) else try w.writeAll(word);
        if (self.unknown_is_flag) try w.writeAll("; areas are not flags");
        if (self.suggestion) |area| try w.print(" (did you mean {s}?)", .{@tagName(area)});
    }

    /// The lines for stderr.
    pub fn renderText(self: DoctorAreaUsageSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("fx doctor: ");
        try self.writeProblem(w, alloc, true);
        try w.writeAll("\n\n");
        for (std.enums.values(Area)) |area| {
            try w.writeAll("  ");
            try w.writeAll(@tagName(area));
            try w.splatByteAll(' ', name_width - @tagName(area).len);
            try w.writeAll(area.summary());
            try w.splatByteAll(' ', summary_width - area.summary().len);
            try w.writeAll(area.reach().label());
            try w.writeByte('\n');
        }
        try w.print("\nChecks share a {d} s time limit (except --deep).", .{doctor_runtime.deadlineSeconds(self.deadline_ms)});
        if (self.mcp_servers) |count| {
            try w.print(" {d} MCP server{s} configured.", .{ count, if (count == 1) "" else "s" });
        }
        try w.writeAll("\nExample: " ++ example ++ "\n");
        return try out.toOwnedSlice();
    }

    /// The usage error shape every command shares, with the areas added.
    pub fn renderJson(self: DoctorAreaUsageSnapshot, alloc: Allocator) ![]u8 {
        var problem: std.Io.Writer.Allocating = .init(alloc);
        defer problem.deinit();
        try self.writeProblem(&problem.writer, alloc, false);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        const Failure = struct { kind: []const u8, @"error": []const u8, code: []const u8 };
        try j.fields(Failure{ .kind = "doctor", .@"error" = problem.written(), .code = self.code() });
        try j.beginArrayField("areas");
        const Entry = struct { name: []const u8, summary: []const u8, reaches: []const u8 };
        for (std.enums.values(Area), 0..) |area, i| {
            if (i > 0) try out.writer.writeByte(',');
            try j.obj(Entry{ .name = @tagName(area), .summary = area.summary(), .reaches = @tagName(area.reach()) });
        }
        try j.endArray();
        try j.key("deadline_ms");
        try out.writer.print("{d}", .{self.deadline_ms});
        if (self.mcp_servers) |count| {
            try j.key("mcp_servers");
            try out.writer.print("{d}", .{count});
        }
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

test "doctor's area usage error lists every area in text and JSON" {
    const alloc = std.testing.allocator;
    const missing: DoctorAreaUsageSnapshot = .{ .mcp_servers = 13 };
    const text = try missing.renderText(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "fx doctor: name what to check, or use --all\n\n  install    this fx and any other fx on PATH"));
    try std.testing.expect(std.mem.find(u8, text, "  mcp        MCP config, and each approved server's tools     starts servers\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\nChecks share a 5 s time limit (except --deep). 13 MCP servers configured.\nExample: fx doctor mcp sessions\n"));

    const missing_json = try missing.renderJson(alloc);
    defer alloc.free(missing_json);
    var parsed_missing = try std.json.parseFromSlice(std.json.Value, alloc, missing_json, .{});
    defer parsed_missing.deinit();
    try std.testing.expectEqual(@as(i64, 5_000), parsed_missing.value.object.get("deadline_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 13), parsed_missing.value.object.get("mcp_servers").?.integer);

    const unknown: DoctorAreaUsageSnapshot = .{ .unknown = "m\x1b[31mpc", .suggestion = .mcp };
    const unknown_text = try unknown.renderText(alloc);
    defer alloc.free(unknown_text);
    try std.testing.expect(std.mem.findScalar(u8, unknown_text, 0x1b) == null);
    try std.testing.expect(std.mem.endsWith(u8, unknown_text, "\nChecks share a 5 s time limit (except --deep).\nExample: fx doctor mcp sessions\n"));
    const json = try unknown.renderJson(alloc);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("DoctorAreaUnknown", root.get("code").?.string);
    try std.testing.expectEqualStrings("unknown area m\x1b[31mpc (did you mean mcp?)", root.get("error").?.string);
    try std.testing.expect(root.get("mcp_servers") == null);
    const areas = root.get("areas").?.array.items;
    try std.testing.expectEqual(std.enums.values(doctor_runtime.Area).len, areas.len);
    try std.testing.expectEqualStrings("mcp", areas[3].object.get("name").?.string);
    try std.testing.expectEqualStrings("servers", areas[3].object.get("reaches").?.string);

    const flag_err: DoctorAreaUsageSnapshot = .{ .unknown = "--mcps", .unknown_is_flag = true, .suggestion = .mcp, .mcp_servers = 1 };
    const flag_text = try flag_err.renderText(alloc);
    defer alloc.free(flag_text);
    try std.testing.expect(std.mem.startsWith(u8, flag_text, "fx doctor: unknown flag --mcps; areas are not flags (did you mean mcp?)\n\n"));
    try std.testing.expect(std.mem.endsWith(u8, flag_text, "\nChecks share a 5 s time limit (except --deep). 1 MCP server configured.\nExample: fx doctor mcp sessions\n"));
    const flag_json = try flag_err.renderJson(alloc);
    defer alloc.free(flag_json);
    var parsed_flag = try std.json.parseFromSlice(std.json.Value, alloc, flag_json, .{});
    defer parsed_flag.deinit();
    try std.testing.expectEqualStrings("DoctorAreaFlag", parsed_flag.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("unknown flag --mcps; areas are not flags (did you mean mcp?)", parsed_flag.value.object.get("error").?.string);
}

pub const CreditsSnapshot = struct {
    balance: ?[]const u8 = null,
    used: ?[]const u8 = null,
    plan: ?[]const u8 = null,
    /// The team's Token Pass credit, a separate balance, while it has an
    /// active Token Pass.
    token_pass: ?TokenPassCredit = null,
    /// The Gateway said the team has no active Token Pass (`token_pass: null`),
    /// as opposed to a reply that does not mention Token Pass.
    no_token_pass: bool = false,
    raw_json: ?[]const u8 = null,
    err_message: ?[]const u8 = null,

    pub const TokenPassCredit = struct {
        /// The credit left, or null when the Gateway could not read it.
        remaining: ?[]const u8 = null,
        /// When the credit resets, as the Gateway writes it.
        resets_at: ?[]const u8 = null,
    };

    /// Frees provider-owned fields. `raw_json` remains borrowed presentation
    /// input and is not released here.
    pub fn deinit(self: *CreditsSnapshot, alloc: Allocator) void {
        if (self.balance) |value| alloc.free(value);
        if (self.used) |value| alloc.free(value);
        if (self.plan) |value| alloc.free(value);
        if (self.token_pass) |credit| {
            if (credit.remaining) |value| alloc.free(value);
            if (credit.resets_at) |value| alloc.free(value);
        }
        if (self.err_message) |value| alloc.free(value);
        self.* = undefined;
    }

    fn hasFields(self: CreditsSnapshot) bool {
        return self.balance != null or self.used != null or self.plan != null or self.token_pass != null;
    }

    pub fn render(self: CreditsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| {
            try out.writer.print("[credits] error: {f}\n", .{text_utils.terminalSafe(msg)});
            return try out.toOwnedSlice();
        }

        if (self.balance) |b| {
            try out.writer.print("[credits] balance={f}\n", .{text_utils.terminalSafe(b)});
        }
        if (self.used) |u| {
            try out.writer.print("[credits] used={f}\n", .{text_utils.terminalSafe(u)});
        }
        if (self.plan) |p| {
            try out.writer.print("[credits] plan={f}\n", .{text_utils.terminalSafe(p)});
        }
        if (self.token_pass) |credit| {
            if (credit.remaining) |remaining| try out.writer.print("[credits] token_pass_remaining={f}\n", .{text_utils.terminalSafe(remaining)});
            if (credit.resets_at) |resets_at| try out.writer.print("[credits] token_pass_resets_at={f}\n", .{text_utils.terminalSafe(resets_at)});
        }

        if (!self.hasFields()) {
            if (self.raw_json) |raw| {
                try out.writer.print("[credits] {f}\n", .{text_utils.terminalSafe(raw)});
            } else {
                try out.writer.writeAll("[credits] no data returned by gateway\n");
            }
        }

        return try out.toOwnedSlice();
    }

    pub fn renderInteractiveBody(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| return alloc.print("{f}", .{text_utils.terminalSafe(msg)});
        var wrote_field = false;
        if (self.balance) |balance| {
            try out.writer.print("balance={f}", .{text_utils.terminalSafe(balance)});
            wrote_field = true;
        }
        if (self.used) |used| {
            if (wrote_field) try out.writer.writeByte('\n');
            try out.writer.print("used={f}", .{text_utils.terminalSafe(used)});
            wrote_field = true;
        }
        if (self.plan) |plan| {
            if (wrote_field) try out.writer.writeByte('\n');
            try out.writer.print("plan={f}", .{text_utils.terminalSafe(plan)});
            wrote_field = true;
        }
        if (self.token_pass) |credit| {
            if (credit.remaining) |remaining| {
                if (wrote_field) try out.writer.writeByte('\n');
                try out.writer.print("token_pass_remaining={f}", .{text_utils.terminalSafe(remaining)});
                wrote_field = true;
            }
            if (credit.resets_at) |resets_at| {
                if (wrote_field) try out.writer.writeByte('\n');
                try out.writer.print("token_pass_resets_at={f}", .{text_utils.terminalSafe(resets_at)});
                wrote_field = true;
            }
        }
        if (!self.hasFields()) {
            if (self.raw_json) |raw| {
                try out.writer.print("{f}", .{text_utils.terminalSafe(raw)});
            } else {
                try out.writer.writeAll("no data returned by gateway");
            }
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("{\"kind\":\"credits\"");

        if (self.err_message) |msg| {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(msg, &out.writer);
            try out.writer.writeByte('}');
            return try out.toOwnedSlice();
        }

        inline for (.{ .{ "balance", self.balance }, .{ "used", self.used }, .{ "plan", self.plan } }) |pair| {
            try out.writer.writeAll(",\"");
            try out.writer.writeAll(pair[0]);
            try out.writer.writeAll("\":");
            if (pair[1]) |val| {
                try text_utils.writeJsonCompact(val, &out.writer);
            } else {
                try out.writer.writeAll("null");
            }
        }
        try out.writer.writeAll(",\"token_pass\":");
        if (self.token_pass) |credit| {
            try text_utils.writeJsonCompact(credit, &out.writer);
        } else {
            try out.writer.writeAll("null");
        }

        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

pub const UpgradeSnapshot = struct {
    current: []const u8,
    latest: []const u8,
    channel: []const u8 = "stable",
    current_channel: []const u8 = "stable",
    current_revision: []const u8 = "",
    latest_revision: []const u8 = "",
    status: Status,
    err_message: ?[]const u8 = null,

    pub const Status = enum {
        upgraded,
        up_to_date,
        failed,

        fn label(self: Status) []const u8 {
            return switch (self) {
                .upgraded => "upgraded",
                .up_to_date => "up_to_date",
                .failed => "failed",
            };
        }
    };

    pub fn render(self: UpgradeSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: UpgradeSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| {
            try out.writer.print("error: {s}\n", .{msg});
            return try out.toOwnedSlice();
        }

        switch (self.status) {
            .upgraded => {
                try out.writer.writeAll("upgraded to ");
                if (std.mem.eql(u8, self.channel, "dev") and self.latest_revision.len > 0) {
                    try out.writer.print("dev {s} (", .{shortRevision(self.latest_revision)});
                    try writeVersionWithPrefix(&out.writer, self.latest);
                    try out.writer.writeByte(')');
                } else {
                    try writeVersionWithPrefix(&out.writer, self.latest);
                }
                try out.writer.writeByte('\n');
                const channel = update_target.Channel.parse(self.channel) orelse .stable;
                if (update_notes.destination(
                    channel,
                    self.latest,
                    self.current_revision,
                    self.latest_revision,
                )) |notes| {
                    try update_notes.writeLabel(notes.kind, &out.writer);
                    try out.writer.writeAll(": ");
                    try notes.writeUrl(&out.writer);
                    try out.writer.writeByte('\n');
                }
            },
            .up_to_date => {
                // fx refuses an older target, a dev build with a lower build number
                // or a stable release with a lower version, so the line names the
                // running build, not the target's.
                const running_known = self.current_revision.len > 0;
                const revision = if (running_known) self.current_revision else self.latest_revision;
                const version = if (running_known) self.current else self.latest;
                if (std.mem.eql(u8, self.channel, "dev") and revision.len > 0) {
                    try out.writer.print("fx dev {s} is already up to date (", .{shortRevision(revision)});
                    try writeVersionWithPrefix(&out.writer, version);
                } else {
                    try out.writer.writeAll("fx is already up to date (");
                    try writeVersionWithPrefix(&out.writer, if (self.current.len > 0) self.current else self.latest);
                }
                try out.writer.writeAll(")\n");
            },
            .failed => try out.writer.writeAll("upgrade failed\n"),
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: UpgradeSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("{\"kind\":\"upgrade\"");

        if (self.err_message) |msg| {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(msg, &out.writer);
            try out.writer.writeByte('}');
            return try out.toOwnedSlice();
        }

        try out.writer.writeAll(",\"current\":");
        try text_utils.writeJsonCompact(self.current, &out.writer);
        try out.writer.writeAll(",\"latest\":");
        try text_utils.writeJsonCompact(self.latest, &out.writer);
        if (!std.mem.eql(u8, self.channel, "stable") or
            !std.mem.eql(u8, self.current_channel, "stable") or
            self.latest_revision.len > 0)
        {
            try out.writer.writeAll(",\"channel\":");
            try text_utils.writeJsonCompact(self.channel, &out.writer);
            try out.writer.writeAll(",\"current_channel\":");
            try text_utils.writeJsonCompact(self.current_channel, &out.writer);
            try out.writer.writeAll(",\"current_revision\":");
            try text_utils.writeJsonCompact(self.current_revision, &out.writer);
            try out.writer.writeAll(",\"latest_revision\":");
            try text_utils.writeJsonCompact(self.latest_revision, &out.writer);
        }
        try out.writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(self.status.label(), &out.writer);
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

fn shortRevision(revision: []const u8) []const u8 {
    return revision[0..@min(revision.len, 12)];
}

fn writeVersionWithPrefix(writer: *std.Io.Writer, version: []const u8) !void {
    if (version.len == 0 or version[0] != 'v') {
        try writer.writeByte('v');
    }
    try writer.writeAll(version);
}

fn displayGrantTarget(alloc: Allocator, workspace_root: []const u8, grant: types.PermissionGrant) ![]u8 {
    if (std.mem.eql(u8, grant.tool_name, "run_command") or std.mem.eql(u8, grant.tool_name, "bash")) {
        return alloc.dupe(u8, grant.target_path);
    }

    if (std.Io.Dir.path.isAbsolute(grant.target_path)) {
        return std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, grant.target_path);
    }

    return alloc.dupe(u8, grant.target_path);
}

/// What `/permissions` and `fx permissions` say of a rule that names an MCP
/// tool the way only an older fx did. Such a name never allows, but a deny or
/// ask still holds each tool an older fx could have given it
/// (`tool_names.olderFxAliasOf`): for a name of 64 bytes, every tool whose
/// permission name starts with what it kept, and for a shorter numbered
/// name, only the tool whose permission name is what it kept. The words
/// say "each tool an older fx could have given that name", which is true in
/// both cases. `article` is "the" or "The". Terminal-safe.
fn writeOlderAliasWarning(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule) std.Io.Writer.Error!void {
    try writer.print("{s} rule {s} {f} names an MCP tool the way an older fx did. If fx cut that name short or ended it with a number, ", .{ article, @tagName(rule.action), text_utils.terminalSafe(rule.permission) });
    try writer.writeAll(switch (rule.action) {
        .allow => "this rule allows no tool now, and fx asks before it runs that tool. To allow it without asking, add the rule again with mcp_, its server, _, and the tool's own name, in full.",
        .deny => "this rule still denies each tool an older fx could have given that name. To deny only the tool you mean, add the rule again with mcp_, its server, _, and the tool's own name, in full.",
        .ask => "fx still asks before it runs each tool an older fx could have given that name. To ask only for the tool you mean, add the rule again with mcp_, its server, _, and the tool's own name, in full.",
    });
}

/// Where a person can read the name the agent calls an MCP tool by, the name
/// an allow must use: the rows name the tool in words, and `fx mcp show` and
/// `/mcp` give its own name, so only the agent's search results, which Ctrl+O
/// shows, and `fx mcp call list` in a command fx's shell tool runs, give it.
const where_agent_name = "Ctrl+O shows that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.";

/// What `/permissions` and `fx permissions` say of an exact allow of a
/// permission name more than one MCP tool could have. Terminal-safe.
fn writePermissionOnlyAllowWarning(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule) std.Io.Writer.Error!void {
    try writer.print("{s} rule allow {f} names an MCP tool by its permission name, not by the name the agent calls it by, so fx now asks before it runs that tool. To allow it without asking, add the rule again with the name the agent calls it by. " ++ where_agent_name, .{ article, text_utils.terminalSafe(rule.permission) });
}

fn writeLongWildcardWarning(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule) std.Io.Writer.Error!void {
    try writer.print("{s} rule allow {f} has more than {d} characters before its first *. When an MCP tool's full name is too long, or has a character a name can't have, the name the agent calls it by keeps only its first {d} characters and ends in a hash, so this rule can't match that name, and fx now asks before it runs such a tool. To allow one without asking, add a rule with the name the agent calls it by. " ++ where_agent_name, .{ article, text_utils.terminalSafe(rule.permission), tool_names.hashed_start_bytes, tool_names.hashed_start_bytes });
}

fn writePermissionRulesText(writer: *std.Io.Writer, rules: types.PermissionRuleSet) !void {
    if (rules.rules.len == 0) {
        try writer.writeAll("[permissions] configured rules: (none)\n");
        return;
    }

    try writer.writeAll("[permissions] configured rules:\n");
    // Rules come from the settings files.
    for (rules.rules) |rule| {
        try writer.print(" - {s} {f} -> {f}\n", .{ @tagName(rule.action), text_utils.terminalSafe(rule.permission), text_utils.terminalSafe(rule.pattern) });
    }
}

fn writePermissionRulesJson(writer: *std.Io.Writer, rules: types.PermissionRuleSet) !void {
    try writer.writeByte('[');
    for (rules.rules, 0..) |rule, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"permission\":");
        try text_utils.writeJsonCompact(rule.permission, writer);
        try writer.writeAll(",\"pattern\":");
        try text_utils.writeJsonCompact(rule.pattern, writer);
        try writer.writeAll(",\"action\":");
        try text_utils.writeJsonCompact(@tagName(rule.action), writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

const DoctorCheckCounts = struct {
    ok: usize = 0,
    warn: usize = 0,
    fail: usize = 0,
};

fn countDoctorChecks(checks: []const doctor_runtime.Check) DoctorCheckCounts {
    var counts: DoctorCheckCounts = .{};
    for (checks) |entry| {
        switch (entry.status) {
            .ok => counts.ok += 1,
            .warn => counts.warn += 1,
            .fail => counts.fail += 1,
        }
    }
    return counts;
}

fn doctorStatusMark(status: doctor_runtime.CheckStatus) []const u8 {
    return switch (status) {
        .ok => "\u{2713}",
        .warn => "!",
        .fail => "\u{2717}",
    };
}

const doctor_field_width = 13;
/// The check name column, wide enough for `mcp_config`.
const doctor_name_width = 11;
/// Where a check's detail starts: two spaces, the mark, a space, the name.
const doctor_detail_column = 4 + doctor_name_width;
/// Where a fix's text starts, after `fix: ` under the detail.
const doctor_fix_column = doctor_detail_column + "fix: ".len;
/// Below this many columns for the text, wrapping would leave too little on
/// each line, so the text is written whole and the terminal wraps it.
const doctor_min_wrap_width = 20;

/// Writes `raw` made terminal-safe, starting at column `indent`. With a
/// known `columns`, it breaks at the last space that fits before the edge
/// and starts each next line at `indent`; a word wider than a whole line
/// breaks at the edge, between whole characters, emoji sequences included.
fn writeDoctorWrapped(w: *std.Io.Writer, alloc: Allocator, raw: []const u8, indent: usize, columns: ?usize) !void {
    const width = columns orelse return writeTerminalSafe(w, alloc, raw);
    if (width < indent + doctor_min_wrap_width) return writeTerminalSafe(w, alloc, raw);
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    var rest = display_width.trimBreakWhitespace(encoded.bytes);
    // Rows of only zero-width characters go with the break next to them
    // (`display_width.zeroWidthRowsLenAtLineStart`).
    rest = rest[display_width.zeroWidthRowsLenAtLineStart(rest, width - indent)..];
    var first = true;
    while (rest.len > 0) {
        var line = display_width.wrapCutIgnoringAnsi(rest, width - indent);
        // A single character wider than the line still takes one line.
        if (line.len == 0) line = rest[0..display_width.displayUnitAt(rest, 0).byte_len];
        if (!first) {
            try w.writeByte('\n');
            try w.splatByteAll(' ', indent);
        }
        try w.writeAll(std.mem.trimEnd(u8, line, " \t"));
        rest = display_width.trimBreakWhitespace(rest[line.len..]);
        rest = rest[display_width.zeroWidthRowsLenAfterBreak(rest, width - indent)..];
        first = false;
    }
}

fn writeDoctorFieldLabel(w: *std.Io.Writer, label: []const u8) !void {
    try w.writeAll("  ");
    try w.writeAll(label);
    try w.splatByteAll(' ', doctor_field_width -| label.len);
}

fn writeDoctorField(w: *std.Io.Writer, alloc: Allocator, label: []const u8, value: []const u8, columns: ?usize) !void {
    try writeDoctorFieldLabel(w, label);
    try writeDoctorWrapped(w, alloc, value, 2 + doctor_field_width, columns);
    try w.writeByte('\n');
}

/// SGR codes for the doctor report, written only when color is on.
const DoctorPaint = struct {
    color: bool,

    const Tone = enum { bold, dim, green, yellow, red };

    fn begin(paint: DoctorPaint, w: *std.Io.Writer, tone: Tone) !void {
        if (!paint.color) return;
        try w.writeAll(switch (tone) {
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .green => "\x1b[32m",
            .yellow => "\x1b[33m",
            .red => "\x1b[31m",
        });
    }

    fn end(paint: DoctorPaint, w: *std.Io.Writer) !void {
        if (paint.color) try w.writeAll("\x1b[0m");
    }
};

fn checkStatusLabel(status: doctor_runtime.CheckStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .warn => "warn",
        .fail => "fail",
    };
}

fn writeSessionHistoryTurnText(writer: *std.Io.Writer, alloc: Allocator, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.print("[compacted] removed_turns={d} compactions={d}\n", .{ entry.removed_turn_count, entry.compaction_count });
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const rendered = compactor.modelText(arena_state.allocator(), entry.summary, toolbox.call_name) catch null;
            try writeTextBlock(writer, alloc, rendered orelse entry.summary);
        },
        .assistant => |entry| {
            try writeSessionUserTurnText(writer, alloc, entry.user);
            try writeSessionExecutionText(writer, alloc, entry.execution);
            try writer.writeAll("[assistant]\n");
            try writeTextBlock(writer, alloc, entry.assistant);
        },
        .interrupted => |entry| {
            try writeSessionUserTurnText(writer, alloc, entry.user);
            try writeSessionExecutionText(writer, alloc, entry.execution);
            if (entry.assistant) |assistant| {
                try writer.writeAll("[assistant]\n");
                try writeTextBlock(writer, alloc, assistant);
            }
            try writer.writeAll(if (entry.steering_handoff) "[steering handoff]\n" else "[interrupted]\n");
            if (entry.tool_call) |tool_call| {
                try writer.print("tool_call_id: {f}\n", .{text_utils.terminalSafe(tool_call.id)});
                try writer.print("tool_name: {f}\n", .{text_utils.terminalSafe(tool_call.name)});
            } else {
                try writer.writeAll("tool: (none)\n");
            }
            if (entry.completed_tool_names.len > 0) {
                try writer.writeAll("completed_tools: ");
                for (entry.completed_tool_names, 0..) |name, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.print("{f}", .{text_utils.terminalSafe(name)});
                }
                try writer.writeByte('\n');
            }
        },
    }
}

fn writeSessionExecutionText(writer: *std.Io.Writer, alloc: Allocator, execution: types.ExecutionMemory) !void {
    if (execution.isEmpty()) return;

    try writer.writeAll("[execution]\n");
    for (execution.tool_steps) |step| {
        if (step.assistant) |assistant| {
            try writer.writeAll("assistant:\n");
            try writeTextBlock(writer, alloc, assistant);
        }
        for (step.tool_calls) |call| {
            try writer.print("tool_call: {f} {f}\n", .{ text_utils.terminalSafe(call.id), text_utils.terminalSafe(call.name) });
            try writer.writeAll("arguments:\n");
            try writeTextBlock(writer, alloc, call.arguments_json);
        }
        for (step.tool_results) |result| {
            try writer.print(
                "tool_result: {f} {f} {s}\n",
                .{ text_utils.terminalSafe(result.tool_call_id), text_utils.terminalSafe(result.tool_name), @tagName(result.status) },
            );
            try writer.writeAll("output:\n");
            try writeTextBlock(writer, alloc, result.output);
        }
    }
    for (execution.files) |file| {
        try writer.print(
            "file: {s} {s} {f}\n",
            .{ @tagName(file.action), @tagName(file.status), text_utils.terminalSafe(file.path) },
        );
    }
}

fn writeSessionUserTurnText(writer: *std.Io.Writer, alloc: Allocator, user: types.UserTurn) !void {
    try writer.writeAll("[user]\n");
    try writeTextBlock(writer, alloc, user.text);
    if (user.images.len > 0) {
        try writer.print("[images] {d}\n", .{user.images.len});
        for (user.images) |image| {
            try writer.print(" - {f} ({f})\n", .{ text_utils.terminalSafe(image.path), text_utils.terminalSafe(image.media_type) });
        }
    }
}

/// Saved text as a terminal can show it: lines and tabs stay, and every
/// other control byte becomes a visible escape, so a model's or a tool's
/// own sequences never reach the terminal.
fn writeTextBlock(writer: *std.Io.Writer, alloc: Allocator, text: []const u8) !void {
    if (text.len == 0) {
        try writer.writeAll("(empty)\n");
        return;
    }

    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, text);
    try writer.writeAll(safe.items);
    if (safe.items.len == 0 or safe.items[safe.items.len - 1] != '\n') try writer.writeByte('\n');
}

fn writeSessionHistoryTurnJson(writer: *std.Io.Writer, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.writeAll("{\"kind\":\"compacted_summary\",\"summary\":");
            try text_utils.writeJsonCompact(entry.summary, writer);
            try writer.print(",\"removed_turn_count\":{d},\"compaction_count\":{d}", .{ entry.removed_turn_count, entry.compaction_count });
            try writer.writeByte('}');
        },
        .assistant => |entry| {
            try writer.writeAll("{\"kind\":\"assistant\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            try text_utils.writeJsonCompact(entry.assistant, writer);
            try writer.writeAll(",\"execution\":");
            try session_json.writeExecutionMemoryJson(writer, entry.execution);
            try writer.writeByte('}');
        },
        .interrupted => |entry| {
            try writer.writeAll("{\"kind\":\"interrupted\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            if (entry.assistant) |assistant| {
                try text_utils.writeJsonCompact(assistant, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"tool_call\":");
            if (entry.tool_call) |tool_call| {
                try writer.writeAll("{\"id\":");
                try text_utils.writeJsonCompact(tool_call.id, writer);
                try writer.writeAll(",\"name\":");
                try text_utils.writeJsonCompact(tool_call.name, writer);
                try writer.writeAll(",\"arguments_json\":");
                try text_utils.writeJsonCompact(tool_call.arguments_json, writer);
                try writer.writeByte('}');
            } else {
                try writer.writeAll("null");
            }
            if (entry.steering_handoff) try writer.writeAll(",\"steering_handoff\":true");
            try writer.writeAll(",\"completed_tool_names\":[");
            for (entry.completed_tool_names, 0..) |name, i| {
                if (i > 0) try writer.writeByte(',');
                try text_utils.writeJsonCompact(name, writer);
            }
            try writer.writeByte(']');
            if (!entry.execution.isEmpty()) {
                try writer.writeAll(",\"execution\":");
                try session_json.writeExecutionMemoryJson(writer, entry.execution);
            }
            try writer.writeByte('}');
        },
    }
}

fn writeSessionUserTurnJson(writer: *std.Io.Writer, user: types.UserTurn) !void {
    try writer.writeAll("{\"text\":");
    try text_utils.writeJsonCompact(user.text, writer);
    try writer.writeAll(",\"images\":[");

    for (user.images, 0..) |image, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"path\":");
        try text_utils.writeJsonCompact(image.path, writer);
        try writer.writeAll(",\"media_type\":");
        try text_utils.writeJsonCompact(image.media_type, writer);
        try writer.writeByte('}');
    }

    try writer.writeAll("]}");
}

test "command failure snapshot renders stable escaped json" {
    const rendered = try (CommandFailureSnapshot{
        .kind = "models",
        .message = "could not list \"models\"",
        .code = "ConnectionRefused",
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(rendered);

    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"error\":\"could not list \\\"models\\\"\",\"code\":\"ConnectionRefused\"}",
        rendered,
    );
}

test "core status snapshot text and json stay stable" {
    const snapshot = StatusSnapshot{
        .model = "alpha",
        .auth_help = "fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.",
        .permission_mode = .ask,
        .workspace_root = "/tmp/fx",
        .history_turns = 3,
        .session_permission_grants = 1,
        .agent_step_limit = 24,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[status] model=alpha\n[status] update_channel=stable\n[status] build_channel=stable\n[status] auth=missing\n[status] auth_refreshable=false\n[status] auth_help=fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.\n[status] permission_mode=ask\n[status] workspace=/tmp/fx\n[status] history_turns=3\n[status] session_permission_grants=1\n[status] agent_step_limit=24\n[status] ultrafast_requested=false\n",
        text,
    );

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"alpha\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"missing\",\"auth_refreshable\":false,\"auth_help\":\"fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.\",\"permission_mode\":\"ask\",\"workspace\":\"/tmp/fx\",\"history_turns\":3,\"session_permission_grants\":1,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        json,
    );
}

test "core status snapshot includes selected team when present" {
    const snapshot = StatusSnapshot{
        .model = "alpha",
        .auth = .{ .active_source = .fx_login, .team = "example-team" },
        .permission_mode = .ask,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[status] model=alpha\n[status] update_channel=stable\n[status] build_channel=stable\n[status] auth=fx login\n[status] auth_refreshable=true\n[status] team=example-team\n[status] permission_mode=ask\n[status] workspace=/tmp/fx\n[status] history_turns=0\n[status] session_permission_grants=0\n[status] agent_step_limit=24\n[status] ultrafast_requested=false\n",
        text,
    );

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"alpha\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"fx login\",\"auth_refreshable\":true,\"team\":\"example-team\",\"permission_mode\":\"ask\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        json,
    );
}

test "status distinguishes the selected model route from connected providers" {
    const snapshot = StatusSnapshot{
        .model = "gpt-5.4",
        .provider = .codex,
        .auth = .{
            .active_source = .chatgpt_subscription,
            .gateway_connected = true,
            .chatgpt_connected = true,
        },
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "model_source=Codex subscription") != null);
    try std.testing.expect(std.mem.find(u8, text, "connected_providers=Vercel AI Gateway, Codex") != null);
    try std.testing.expectEqualStrings(
        \\[status] model=gpt-5.4
        \\[status] model_source=Codex subscription
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=Codex subscription
        \\[status] connected_providers=Vercel AI Gateway, Codex
        \\[status] auth_refreshable=true
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , text);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"model_source\":\"Codex subscription\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"connected_providers\":[\"vercel-ai-gateway\",\"codex\"]") != null);
    try std.testing.expect(std.mem.find(u8, json, "model_origin") == null);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"gpt-5.4\",\"model_source\":\"Codex subscription\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"Codex subscription\",\"connected_providers\":[\"vercel-ai-gateway\",\"codex\"],\"auth_refreshable\":true,\"permission_mode\":\"auto\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        json,
    );
}

test "status reports where the model came from alongside the model" {
    const snapshot = StatusSnapshot{
        .model = "gpt-5.4",
        .model_origin = "FX_MODEL",
        .provider = .codex,
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        \\[status] model=gpt-5.4
        \\[status] model_origin=FX_MODEL
        \\[status] model_source=Codex subscription
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=missing
        \\[status] connected_providers=none
        \\[status] auth_refreshable=false
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , text);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"gpt-5.4\",\"model_origin\":\"FX_MODEL\",\"model_source\":\"Codex subscription\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"missing\",\"connected_providers\":[],\"auth_refreshable\":false,\"permission_mode\":\"auto\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        json,
    );
}

/// Checks that `actual` is `full` with its one `part` taken out, so the
/// render that leaves `part` out still draws everything else.
fn expectSnapshotWithout(full: []const u8, part: []const u8, actual: []const u8) !void {
    const alloc = std.testing.allocator;
    const at = std.mem.find(u8, full, part) orelse return error.TestExpectedEqual;
    const expected = try std.mem.concat(alloc, u8, &.{ full[0..at], full[at + part.len ..] });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
}

fn hooksTestStatus(hooks: HooksStatus) StatusSnapshot {
    return .{
        .model = "gpt-5.4",
        .permission_mode = .auto,
        .workspace_root = "/w",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
        .hooks = hooks,
    };
}

test "status says whether hooks run here, and what is wrong, in text" {
    const alloc = std.testing.allocator;
    const problems = [_]HookProblem{
        .{ .file = "/w/.fx/hooks.json", .where = "hooks.Nope", .message = "unknown event \"Nope\"" },
        .{ .file = "/w/.fx/hooks.json", .where = "hooks.Stop", .message = "bad matcher" },
    };

    const off = try hooksTestStatus(.{ .summary = .{
        .enabled = false,
        .count = 1,
        .trusted = 0,
        .waiting = 1,
        .disabled = 0,
        .trust_refused = false,
        .problems = &.{},
    } }).renderText(alloc);
    defer alloc.free(off);
    try std.testing.expect(std.mem.find(u8, off, "[status] hooks=off (experimental.hooks)\n") != null);
    try std.testing.expect(std.mem.find(u8, off, "[status] hooks=1") == null);

    const clean = try hooksTestStatus(.{ .summary = .{
        .enabled = true,
        .count = 2,
        .trusted = 2,
        .waiting = 0,
        .disabled = 0,
        .trust_refused = false,
        .problems = &.{},
    } }).renderText(alloc);
    defer alloc.free(clean);
    try std.testing.expect(std.mem.find(u8, clean, "[status] hooks=2 (2 trusted, 0 waiting for trust)\n") != null);

    const one_problem = try hooksTestStatus(.{ .summary = .{
        .enabled = true,
        .count = 1,
        .trusted = 0,
        .waiting = 1,
        .disabled = 0,
        .trust_refused = false,
        .problems = problems[0..1],
    } }).renderText(alloc);
    defer alloc.free(one_problem);
    try std.testing.expect(std.mem.find(u8, one_problem, "[status] hooks=1 (0 trusted, 1 waiting for trust, 1 problem)\n") != null);

    const counted = try hooksTestStatus(.{ .summary = .{
        .enabled = true,
        .count = 3,
        .trusted = 2,
        .waiting = 1,
        .disabled = 1,
        .trust_refused = true,
        .problems = &problems,
    } }).renderText(alloc);
    defer alloc.free(counted);
    try std.testing.expect(std.mem.find(
        u8,
        counted,
        "[status] hooks=3 (2 trusted, 1 waiting for trust, 1 disabled, 2 problems; the trust file was refused)\n",
    ) != null);

    const unavailable = try hooksTestStatus(.unavailable).renderText(alloc);
    defer alloc.free(unavailable);
    try std.testing.expect(std.mem.find(u8, unavailable, "[status] hooks=unavailable\n") != null);

    const unchecked = try hooksTestStatus(.not_checked).renderText(alloc);
    defer alloc.free(unchecked);
    try std.testing.expect(std.mem.find(u8, unchecked, "hooks=") == null);
    try std.testing.expectEqualStrings(
        \\[status] model=gpt-5.4
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=missing
        \\[status] auth_refreshable=false
        \\[status] permission_mode=auto
        \\[status] workspace=/w
        \\[status] hooks=unavailable
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , unavailable);
    try expectSnapshotWithout(unavailable, "[status] hooks=unavailable\n", unchecked);
}

test "status JSON carries the hook counts, and null when they could not be read" {
    const alloc = std.testing.allocator;
    const problems = [_]HookProblem{
        .{ .file = "/w/.fx/hooks.json", .where = "hooks.Nope", .message = "unknown event \"Nope\"" },
        .{ .file = "/w/.fx/hooks.json", .where = "hooks.Stop", .message = "bad matcher" },
    };

    const counted = try hooksTestStatus(.{ .summary = .{
        .enabled = true,
        .count = 3,
        .trusted = 2,
        .waiting = 1,
        .disabled = 1,
        .trust_refused = true,
        .problems = &problems,
    } }).renderJson(alloc);
    defer alloc.free(counted);
    try std.testing.expect(std.mem.endsWith(
        u8,
        counted,
        ",\"hooks\":{\"enabled\":true,\"count\":3,\"trusted\":2,\"waiting\":1,\"changed\":0,\"disabled\":1,\"problems\":2,\"trust_refused\":true}}",
    ));

    const changed = try hooksTestStatus(.{ .summary = .{
        .enabled = true,
        .count = 1,
        .trusted = 0,
        .waiting = 0,
        .changed = 1,
        .disabled = 0,
        .trust_refused = false,
        .problems = &.{},
    } }).renderJson(alloc);
    defer alloc.free(changed);
    try std.testing.expect(std.mem.endsWith(u8, changed, ",\"hooks\":{\"enabled\":true,\"count\":1,\"trusted\":0,\"waiting\":0,\"changed\":1,\"disabled\":0,\"problems\":0,\"trust_refused\":false}}"));

    const unavailable = try hooksTestStatus(.unavailable).renderJson(alloc);
    defer alloc.free(unavailable);
    try std.testing.expect(std.mem.endsWith(u8, unavailable, ",\"hooks\":null}"));

    const unchecked = try hooksTestStatus(.not_checked).renderJson(alloc);
    defer alloc.free(unchecked);
    try std.testing.expect(std.mem.find(u8, unchecked, "\"hooks\"") == null);
    try std.testing.expectEqualStrings(
        \\{"kind":"status","model":"gpt-5.4","update_channel":"stable","build_channel":"stable","build_revision":"","auth":"missing","auth_refreshable":false,"permission_mode":"auto","workspace":"/w","history_turns":0,"session_permission_grants":0,"agent_step_limit":24,"ultrafast_requested":false,"hooks":null}
    , unavailable);
    try expectSnapshotWithout(unavailable, ",\"hooks\":null", unchecked);
}

test "status reports the effort a new session starts with after the model" {
    const snapshot = StatusSnapshot{
        .model = "provider/model",
        .model_origin = "settings",
        .effort = types.ReasoningEffort.literal("xhigh"),
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        \\[status] model=provider/model
        \\[status] model_origin=settings
        \\[status] effort=xhigh
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=missing
        \\[status] auth_refreshable=false
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , text);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"kind\":\"status\",\"model\":\"provider/model\",\"model_origin\":\"settings\",\"effort\":\"xhigh\","));

    var unresolved = snapshot;
    unresolved.effort = null;
    const plain = try unresolved.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "effort") == null);
    try std.testing.expectEqualStrings(
        \\{"kind":"status","model":"provider/model","model_origin":"settings","effort":"xhigh","update_channel":"stable","build_channel":"stable","build_revision":"","auth":"missing","auth_refreshable":false,"permission_mode":"auto","workspace":"/tmp/fx","history_turns":0,"session_permission_grants":0,"agent_step_limit":24,"ultrafast_requested":false}
    , json);
    try expectSnapshotWithout(json, "\"effort\":\"xhigh\",", plain);
}

test "status text draws escapes in ids, names, and paths as text" {
    const snapshot = StatusSnapshot{
        .model = "acme/\x1b[31mred\x1b]0;owned\x07",
        .provider_endpoint = "http://127.0.0.1/\x1b[2J",
        .auth_help = "sign in\x1b[31m",
        .permission_mode = .ask,
        .workspace_root = "/tmp/\x1b[31mwork",
        .fx_home = "/tmp/\x1b]0;home\x07",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "[status] model=acme/\\x1b[31mred\\x1b]0;owned\\x07\n"));
    try std.testing.expect(std.mem.find(u8, text, "[status] provider_endpoint=http://127.0.0.1/\\x1b[2J\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "[status] workspace=/tmp/\\x1b[31mwork\n") != null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x07) == null);
}

test "status JSON lists the session modes after the permission mode" {
    const modes = [_]mode_contract.ModeSpec{
        .{ .id = "careful", .name = "Careful", .description = "Asks first", .permission_mode = .ask },
        .{ .id = "open", .name = "Open", .permission_mode = .yolo },
    };
    var snapshot = StatusSnapshot{
        .model = "provider/model",
        .permission_mode = .yolo,
        .modes = .{ .current = "open", .all = modes[0..] },
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(
        u8,
        json,
        "\"permission_mode\":\"full-access\",\"mode\":\"open\",\"modes\":[{\"id\":\"careful\",\"name\":\"Careful\",\"description\":\"Asks first\"},{\"id\":\"open\",\"name\":\"Open\",\"description\":\"\"}],\"workspace\":",
    ) != null);

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "careful") == null);
    try std.testing.expect(std.mem.startsWith(u8, text, "[status] model=provider/model\n"));

    try std.testing.expectEqualStrings(
        \\{"kind":"status","model":"provider/model","update_channel":"stable","build_channel":"stable","build_revision":"","auth":"missing","auth_refreshable":false,"permission_mode":"full-access","mode":"open","modes":[{"id":"careful","name":"Careful","description":"Asks first"},{"id":"open","name":"Open","description":""}],"workspace":"/tmp/fx","history_turns":0,"session_permission_grants":0,"agent_step_limit":24,"ultrafast_requested":false}
    , json);
    try std.testing.expectEqualStrings(
        \\[status] model=provider/model
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=missing
        \\[status] auth_refreshable=false
        \\[status] permission_mode=full access
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , text);

    snapshot.modes = null;
    const plain = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "\"modes\"") == null);
    try expectSnapshotWithout(json, ",\"mode\":\"open\",\"modes\":[{\"id\":\"careful\",\"name\":\"Careful\",\"description\":\"Asks first\"},{\"id\":\"open\",\"name\":\"Open\",\"description\":\"\"}]", plain);
    // The text never lists the modes, so it is the same without them.
    const no_modes_text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(no_modes_text);
    try std.testing.expectEqualStrings(no_modes_text, text);
}

test "status JSON lists ACP slash commands when present and omits them when empty" {
    var snapshot = StatusSnapshot{
        .model = "provider/model",
        .permission_mode = .auto,
        .commands = &StatusSnapshot.native_acp_commands,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(
        u8,
        json,
        "\"commands\":[{\"name\":\"compact\",\"description\":\"Summarize context into a fresh window\"},{\"name\":\"rename\",\"description\":\"Rename the session, or name it again from recent messages\"}],\"workspace\":",
    ) != null);

    try std.testing.expectEqualStrings(
        \\{"kind":"status","model":"provider/model","update_channel":"stable","build_channel":"stable","build_revision":"","auth":"missing","auth_refreshable":false,"permission_mode":"auto","commands":[{"name":"compact","description":"Summarize context into a fresh window"},{"name":"rename","description":"Rename the session, or name it again from recent messages"}],"workspace":"/tmp/fx","history_turns":0,"session_permission_grants":0,"agent_step_limit":24,"ultrafast_requested":false}
    , json);

    snapshot.commands = &.{};
    const plain = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "\"commands\"") == null);
    try expectSnapshotWithout(json, "\"commands\":[{\"name\":\"compact\",\"description\":\"Summarize context into a fresh window\"},{\"name\":\"rename\",\"description\":\"Rename the session, or name it again from recent messages\"}],", plain);
}

test "config entries from the environment name their variable" {
    const alloc = std.testing.allocator;
    const entries = [_]settings_entries.Entry{
        .{ .key = "max_agent_steps", .value = .{ .integer = 5 }, .origin = .global },
        .{ .key = "max_agent_steps", .value = .{ .integer = 20 }, .origin = .env, .variable = "FX_MAX_AGENT_STEPS" },
    };
    const snapshot: ConfigSnapshot = .{ .entries = &entries, .workspace_root = "/w", .show_origin = true };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("file:~/.fx/settings.json\tmax_agent_steps=5\nenv:FX_MAX_AGENT_STEPS\tmax_agent_steps=20\n", text);
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "{\"key\":\"max_agent_steps\",\"value\":20,\"origin\":\"env\",\"variable\":\"FX_MAX_AGENT_STEPS\"}") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"origin\":\"global\",\"file\":\"~/.fx/settings.json\"") != null);
}

test "MCP config diagnostic renders in status text and JSON but not interactive body" {
    const snapshot = StatusSnapshot{
        .model = "alpha",
        .permission_mode = .ask,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
        .mcp_config_error = "McpConfigInvalidJson",
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "[status] mcp_config_error=McpConfigInvalidJson\n",
    ) != null);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(
        u8,
        json,
        "\"mcp_config_error\":\"McpConfigInvalidJson\"",
    ) != null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try snapshot.panelRows(arena.allocator());
    var shown: std.Io.Writer.Allocating = .init(arena.allocator());
    for (rows) |row| {
        try std.testing.expect(std.mem.find(u8, row.value, "McpConfigInvalidJson") == null);
        try shown.writer.print("{s}{s}: {s}\n", .{ if (row.item) "- " else "", row.label, row.value });
    }
    try std.testing.expectEqualStrings(
        \\Model: alpha
        \\Auth: missing
        \\Permissions: ask
        \\Workspace: /tmp/fx
        \\Turns: 0
        \\Session grants: 0
        \\Step limit: 24
        \\Ultrafast: not requested
        \\Updates: stable
        \\Build: stable
        \\
    , shown.written());
}

test "MCP config warning renders bounded status text and JSON" {
    const snapshot = StatusSnapshot{
        .model = "test-model",
        .permission_mode = .ask,
        .workspace_root = "/tmp/project",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 10,
        .mcp_config_warning = mcp_contract.ProfileConfigWarning.init(
            .suspicious_server_key,
            "MCP-Servers",
            1,
        ),
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "[status] mcp_config_warning=suspicious_server_key key=MCP-Servers additional_matches=1\n",
    ) != null);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"mcp_config_warning\":{") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"key\":\"MCP-Servers\"") != null);
}

test "status and doctor share a side-effect-free MCP inspection contract" {
    const servers = [_]mcp_health.ConfiguredServerSnapshot{.{
        .configured_name = @constCast("project-docs"),
        .source = .workspace,
        .scope = .profile,
        .workspace_admission = .pending,
        .required = false,
        .transport = .http,
    }};
    const issues = [_]mcp_health.ConfigurationIssue{.{
        .message = @constCast("broken entry was ignored"),
    }};
    const mcp = McpLocalSnapshot{
        .servers = &servers,
        .configuration_issues = &issues,
    };
    const status = StatusSnapshot{
        .model = "alpha",
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
        .mcp = mcp,
    };
    const status_text = try status.renderText(std.testing.allocator);
    defer std.testing.allocator.free(status_text);
    try std.testing.expect(std.mem.find(
        u8,
        status_text,
        "[status] mcp_server=project-docs source=workspace scope=profile admission=pending transport=http connection=not_checked authentication=not_checked",
    ) != null);
    const status_json = try status.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(status_json);
    try std.testing.expect(std.mem.find(
        u8,
        status_json,
        "\"mcp\":{\"connection_check\":\"not_checked\"",
    ) != null);
    try std.testing.expect(std.mem.find(u8, status_json, "\"connection\":\"not_checked\"") != null);
    try std.testing.expect(std.mem.find(u8, status_json, "broken entry was ignored") != null);

    const doctor = DoctorSnapshot{
        .workspace_root = "/tmp/fx",
        .model = "alpha",
        .permission_mode = .auto,
        .agent_step_limit = 24,
        .checks = &.{},
        .mcp = mcp,
    };
    const doctor_json = try doctor.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(doctor_json);
    try std.testing.expect(std.mem.find(
        u8,
        doctor_json,
        "\"mcp\":{\"connection_check\":\"not_checked\"",
    ) != null);
}

test "doctor's MCP rows say what doctor found for each server it checked" {
    const servers = [_]mcp_health.ConfiguredServerSnapshot{
        .{ .configured_name = @constCast("docs"), .source = .profile, .scope = .profile, .required = false, .transport = .stdio },
        .{ .configured_name = @constCast("slow"), .source = .profile, .scope = .profile, .required = false, .transport = .http },
        .{ .configured_name = @constCast("unapproved"), .source = .workspace, .scope = .profile, .workspace_admission = .pending, .required = false, .transport = .stdio },
    };
    const results = [_]McpServerResult{
        .{ .name = "docs", .connection = .ready, .authentication = .ok },
        .{ .name = "slow", .connection = .timed_out, .authentication = .not_checked },
    };
    const doctor = DoctorSnapshot{
        .workspace_root = "/tmp/fx",
        .model = "alpha",
        .permission_mode = .auto,
        .agent_step_limit = 24,
        .checks = &.{},
        .mcp = .{ .servers = &servers, .connection_check = .checked, .results = &results },
    };
    const text = try doctor.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    // The text names how many servers there are; each server's own result
    // is a check line, and the JSON carries every field.
    try std.testing.expect(std.mem.find(u8, text, "  MCP          3 servers\n") != null);
    const json = try doctor.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    for ([_][]const u8{
        "\"connection_check\":\"checked\"",
        "\"name\":\"docs\",\"source\":\"profile\",\"scope\":\"profile\",\"admission\":null,\"required\":false,\"transport\":\"stdio\",\"connection\":\"ready\",\"authentication\":\"ok\"",
        "\"name\":\"slow\",\"source\":\"profile\",\"scope\":\"profile\",\"admission\":null,\"required\":false,\"transport\":\"http\",\"connection\":\"timed_out\",\"authentication\":\"not_checked\"",
        "\"name\":\"unapproved\",\"source\":\"workspace\",\"scope\":\"profile\",\"admission\":\"pending\",\"required\":false,\"transport\":\"stdio\",\"connection\":\"not_checked\",\"authentication\":\"not_checked\"",
    }) |part| try std.testing.expect(std.mem.find(u8, json, part) != null);
}

test "core permissions snapshot text and json stay stable" {
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("write_file"), .target_path = @constCast("/tmp/workspace/src/app.zig"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("run_command"), .target_path = @constCast("/tmp/workspace::npm test"), .shell_epoch = 0 },
    };
    const rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .allow },
        .{ .permission = @constCast("open_url"), .pattern = @constCast("*"), .action = .ask },
    };
    const snapshot = PermissionsSnapshot{
        .workspace_root = "/tmp/workspace",
        .mode = .auto,
        .grants = &grants,
        .rules = .{ .rules = @constCast(&rules) },
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[permissions] mode=auto\n[permissions] configured rules:\n - allow edit -> src/*\n - ask open_url -> *\n[permissions] session grants:\n - write_file -> src/app.zig\n - run_command -> /tmp/workspace::npm test\n",
        text,
    );

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"permissions\",\"mode\":\"auto\",\"grant_count\":2,\"grant_scope\":\"session\",\"runtime_grants_available\":true,\"rules_scope\":\"persistent_config\",\"rules\":[{\"permission\":\"edit\",\"pattern\":\"src/*\",\"action\":\"allow\"},{\"permission\":\"open_url\",\"pattern\":\"*\",\"action\":\"ask\"}],\"grants\":[{\"tool_name\":\"write_file\",\"target_path\":\"/tmp/workspace/src/app.zig\",\"display_target\":\"src/app.zig\"},{\"tool_name\":\"run_command\",\"target_path\":\"/tmp/workspace::npm test\",\"display_target\":\"/tmp/workspace::npm test\"}]}",
        json,
    );
}

test "a rule that names an MCP tool the way an older fx did, or an exact allow of a shared name, is warned about in text and the panel, and JSON keeps its fields" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cut = "mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-";
    // A rule for a plain name covers its tool whatever its alias, so only
    // the cut and the numbered names are warned about, and a listed tool
    // whose own name ends in a number is not.
    const rules = [_]types.PermissionRule{
        .{ .permission = @constCast(cut), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_a_b_c_2"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_a_b_c_3"), .pattern = @constCast("*"), .action = .ask },
        .{ .permission = @constCast(cut[0..62] ++ "_2"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_my-srv_step_2"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_a_b_c"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_Team_notes_echo"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_fixture_get_item"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_fixture_get_item_8010c6f790f03b57"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_a_*"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_tttttttttttttttttttt-long-server-name-for-the-gate-check-xyz_*"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_tttttttttttttttttttt-long-server-name-for-the-gate-check-xyz_*"), .pattern = @constCast("*"), .action = .deny },
    };
    const snapshot = PermissionsSnapshot{
        .workspace_root = "/Users/example/w",
        .mode = .auto,
        .grants = &.{},
        .rules = .{ .rules = @constCast(&rules) },
        .mcp_permission_names = &.{ "mcp_my-srv_step_2", "mcp_a_b_c", "mcp_fixture_get_item" },
        .mcp_permission_only_names = &.{"mcp_fixture_get_item"},
    };
    const text = try snapshot.renderText(arena);
    const older = " names an MCP tool the way an older fx did. If fx cut that name short or ended it with a number, ";
    const in_full = " add the rule again with mcp_, its server, _, and the tool's own name, in full.\n";
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule allow " ++ cut ++ older ++ "this rule allows no tool now, and fx asks before it runs that tool. To allow it without asking," ++ in_full) != null);
    const denies = "this rule still denies each tool an older fx could have given that name. To deny only the tool you mean,";
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule deny mcp_a_b_c_2" ++ older ++ denies ++ in_full) != null);
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule deny " ++ cut[0..62] ++ "_2" ++ older ++ denies ++ in_full) != null);
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule ask mcp_a_b_c_3" ++ older ++ "fx still asks before it runs each tool an older fx could have given that name. To ask only for the tool you mean," ++ in_full) != null);
    // A short numbered name holds only the tool whose permission name is what it kept, so no word claims more.
    try std.testing.expect(std.mem.find(u8, text, "starts the same way") == null);
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule allow mcp_fixture_get_item names an MCP tool by its permission name, not by the name the agent calls it by, so fx now asks before it runs that tool. To allow it without asking, add the rule again with the name the agent calls it by. Ctrl+O shows that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "[permissions] warning: the rule allow mcp_tttttttttttttttttttt-long-server-name-for-the-gate-check-xyz_* has more than 47 characters before its first *. When an MCP tool's full name is too long, or has a character a name can't have, the name the agent calls it by keeps only its first 47 characters and ends in a hash, so this rule can't match that name, and fx now asks before it runs such a tool. To allow one without asking, add a rule with the name the agent calls it by. Ctrl+O shows that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.\n") != null);
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, text, "[permissions] warning:"));
    const rows = try snapshot.panelRows(arena);
    var warned: usize = 0;
    for (rows) |row| if (std.mem.eql(u8, row.label, "Warning")) {
        warned += 1;
        try std.testing.expect(std.mem.startsWith(u8, row.value, "The rule "));
    };
    try std.testing.expectEqual(@as(usize, 6), warned);
    try std.testing.expect(std.mem.find(u8, try snapshot.renderJson(arena), "arning") == null);
}

test "permissions snapshot text draws escapes in rules and grants as text" {
    // ESC, BEL, a C1 CSI, and a BiDi override in each field the text shows.
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("mcp_\x1b[1mwrite"), .target_path = @constCast("/tmp/workspace/src/\x1b]0;t\x07.zig"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("run_command"), .target_path = @constCast("/tmp/workspace::make \u{009b}31m\u{202e}x"), .shell_epoch = 0 },
    };
    const rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_\u{009b}x"), .pattern = @constCast("src/\x1b[2J*"), .action = .allow },
    };
    const snapshot = PermissionsSnapshot{
        .workspace_root = "/tmp/workspace",
        .mode = .auto,
        .grants = &grants,
        .rules = .{ .rules = @constCast(&rules) },
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[permissions] mode=auto\n[permissions] configured rules:\n - allow mcp_\\u{009b}x -> src/\\x1b[2J*\n[permissions] session grants:\n - mcp_\\x1b[1mwrite -> src/\\x1b]0;t\\x07.zig\n - run_command -> /tmp/workspace::make \\u{009b}31m\\u{202e}x\n",
        text,
    );
}

fn checkGrantTargetAllocationFailures(alloc: Allocator) !void {
    const grant: types.PermissionGrant = .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/workspace/src/main.zig"), .shell_epoch = 0 };
    const shown = try displayGrantTarget(alloc, "/tmp/workspace", grant);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("src/main.zig", shown);
}

test "out of memory while showing a grant relative to the workspace is returned, never the absolute path" {
    try testing_allocator.expectEachAllocationFailureReturned(checkGrantTargetAllocationFailures, .{});
}

test "model list explains public-only and rejected-credential catalogs" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{"alpha"};
    const rejected = ModelListSnapshot{ .ids = &ids, .private_models_hidden = true, .public_only_reason = .authenticated_credential_rejected };
    const shown = ModelListSnapshot{ .ids = &ids };
    const cases = [_]struct {
        snapshot: ModelListSnapshot,
        text: []const u8,
        body: []const u8,
    }{
        .{
            .snapshot = .{ .ids = &ids, .private_models_hidden = true, .public_only_reason = .no_credential },
            .text = "[models] 1 available\n - alpha\n[models] Using the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.\n",
            .body = "1 available\n - alpha\nUsing the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.",
        },
        .{
            .snapshot = rejected,
            .text = "[models] 1 available\n - alpha\n[models] Your Gateway credential was rejected; using the public model catalog.\n",
            .body = "1 available\n - alpha\nYour Gateway credential was rejected; using the public model catalog.",
        },
        .{
            .snapshot = .{ .ids = &.{}, .private_models_hidden = true, .public_only_reason = .no_credential },
            .text = "[models] no models returned by gateway\n[models] Using the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.\n",
            .body = "no models returned by gateway\nUsing the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.",
        },
        .{
            .snapshot = .{ .ids = &.{}, .private_models_hidden = true, .public_only_reason = .authenticated_credential_rejected },
            .text = "[models] no models returned by gateway\n[models] Your Gateway credential was rejected; using the public model catalog.\n",
            .body = "no models returned by gateway\nYour Gateway credential was rejected; using the public model catalog.",
        },
        .{
            .snapshot = .{ .ids = &.{}, .provider = .codex },
            .text = "[models] no models returned by Codex subscription\n",
            .body = "no models returned by Codex subscription",
        },
    };

    for (cases) |case| {
        const text = try case.snapshot.renderText(alloc);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);

        const body = try case.snapshot.renderInteractiveBody(alloc);
        defer alloc.free(body);
        try std.testing.expectEqualStrings(case.body, body);
    }

    const json = try rejected.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":true,\"ids\":[\"alpha\"]}",
        json,
    );

    // An API key hides nothing, so the note must stay absent.
    const quiet_text = try shown.renderText(alloc);
    defer alloc.free(quiet_text);
    try std.testing.expect(std.mem.find(u8, quiet_text, "team-private") == null);
    try std.testing.expectEqualStrings("[models] 1 available\n - alpha\n", quiet_text);
    const quiet_body = try shown.renderInteractiveBody(alloc);
    defer alloc.free(quiet_body);
    try std.testing.expect(std.mem.find(u8, quiet_body, "team-private") == null);
    try std.testing.expectEqualStrings("1 available\n - alpha", quiet_body);
}

test "model list json describes each shown model when details are known" {
    const ids = [_][]const u8{ "openai/gpt-6-astra", "provider/plain", "provider/hidden" };
    const details = [_]ModelDetail{
        .{
            .name = "GPT-6 Astra",
            .efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("xhigh") }),
            .fast = true,
            .ultrafast = true,
        },
        .{},
        .{ .name = "Hidden" },
    };
    const json = try (ModelListSnapshot{ .ids = &ids, .details = &details, .limit = 2 }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":3,\"shown_count\":2,\"more_count\":1,\"private_models_hidden\":false," ++
            "\"ids\":[\"openai/gpt-6-astra\",\"provider/plain\"],\"models\":[" ++
            "{\"id\":\"openai/gpt-6-astra\",\"name\":\"GPT-6 Astra\",\"efforts\":[\"low\",\"xhigh\"],\"fast\":true,\"ultrafast\":true}," ++
            "{\"id\":\"provider/plain\",\"efforts\":[],\"fast\":false,\"ultrafast\":false}]}",
        json,
    );
}

test "core model list snapshot handles limits and empty lists" {
    const ids = [_][]const u8{ "alpha", "beta", "gamma" };

    const all_text = try (ModelListSnapshot{ .ids = &ids }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(all_text);
    try std.testing.expectEqualStrings(
        "[models] 3 available\n - alpha\n - beta\n - gamma\n",
        all_text,
    );

    const limit_text = try (ModelListSnapshot{ .ids = &ids, .limit = 2 }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(limit_text);
    try std.testing.expectEqualStrings(
        "[models] 3 available\n - alpha\n - beta\n ... and 1 more\n",
        limit_text,
    );

    const limit_json = try (ModelListSnapshot{ .ids = &ids, .limit = 2 }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(limit_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":3,\"shown_count\":2,\"more_count\":1,\"private_models_hidden\":false,\"ids\":[\"alpha\",\"beta\"]}",
        limit_json,
    );

    const empty_text = try (ModelListSnapshot{ .ids = &.{} }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(empty_text);
    try std.testing.expectEqualStrings("[models] no models returned by gateway\n", empty_text);

    const empty_json = try (ModelListSnapshot{ .ids = &.{} }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(empty_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":0,\"shown_count\":0,\"more_count\":0,\"private_models_hidden\":false,\"ids\":[]}",
        empty_json,
    );
}

test "model list text draws escapes in model ids and connection names as text, and its json keeps them" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{"acme/\x1b[31mred\x1b]0;owned\x07"};
    const other_ids = [_][]const u8{"local\xc2\x9b31m"};
    const connections = [_]ConnectionModels{.{ .name = "conn\x1b[2J", .mod_name = "kit\x07", .ids = &other_ids }};
    const snapshot = ModelListSnapshot{ .ids = &ids, .connections = &connections };

    const text = try snapshot.renderText(alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "[models] 1 available\n - acme/\\x1b[31mred\\x1b]0;owned\\x07\n" ++
            "[models] conn\\x1b[2J (mod kit\\x07): 1 declared\n - local\\u{009b}31m\n" ++
            "[models] use one with fx provider <name> or /provider\n",
        text,
    );

    const body = try snapshot.renderInteractiveBody(alloc);
    defer alloc.free(body);
    try std.testing.expectEqualStrings("1 available\n - acme/\\x1b[31mred\\x1b]0;owned\\x07", body);

    const json = try snapshot.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\\u001b[31mred") != null);
}

test "model list adds one section per other connection in text and json" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{"local-model"};
    const demo_ids = [_][]const u8{"openai/gpt-4.1-mini"};
    const remote_ids = [_][]const u8{ "remote-a", "remote-b" };
    const connections = [_]ConnectionModels{
        .{ .name = "gw-demo", .mod_name = "demo-kit", .ids = &demo_ids },
        .{ .name = "remote", .mod_name = null, .ids = &remote_ids },
        .{ .name = "quiet", .mod_name = "quiet-kit", .ids = &.{} },
    };
    const snapshot = ModelListSnapshot{ .ids = &ids, .connections = &connections };

    const text = try snapshot.renderText(alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "[models] 1 available\n - local-model\n" ++
            "[models] gw-demo (mod demo-kit): 1 declared\n - openai/gpt-4.1-mini\n" ++
            "[models] remote (settings): 2 declared\n - remote-a\n - remote-b\n" ++
            "[models] quiet (mod quiet-kit): no models declared\n" ++
            "[models] use one with fx provider <name> or /provider\n",
        text,
    );

    const json = try snapshot.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":false,\"ids\":[\"local-model\"]," ++
            "\"connections\":[" ++
            "{\"name\":\"gw-demo\",\"source\":\"mod\",\"mod\":\"demo-kit\",\"ids\":[\"openai/gpt-4.1-mini\"]}," ++
            "{\"name\":\"remote\",\"source\":\"settings\",\"mod\":null,\"ids\":[\"remote-a\",\"remote-b\"]}," ++
            "{\"name\":\"quiet\",\"source\":\"mod\",\"mod\":\"quiet-kit\",\"ids\":[]}]}",
        json,
    );

    const plain = ModelListSnapshot{ .ids = &ids };
    const plain_text = try plain.renderText(alloc);
    defer alloc.free(plain_text);
    try std.testing.expectEqualStrings("[models] 1 available\n - local-model\n", plain_text);
    const plain_json = try plain.renderJson(alloc);
    defer alloc.free(plain_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":false,\"ids\":[\"local-model\"]}",
        plain_json,
    );
}

test "core session list snapshot text and json stay stable" {
    const sessions = [_]session_store.SessionSummary{
        .{
            .id = @constCast("abc"),
            .workspace_root = @constCast("/tmp/workspace"),
            .origin_workspace_root = @constCast("/tmp/origin"),
            .title = @constCast("Session title"),
            .preview = @constCast("Session title\npreview line"),
            .display_metadata_present = true,
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("es"),
            .history_len = 3,
        },
    };

    const text = try (SessionListSnapshot{ .sessions = &sessions }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "1 saved session in this workspace, newest first\n\n" ++
            "TITLE          TURNS  UPDATED   SESSION ID\n" ++
            "Session title      3  just now  abc\n\n" ++
            "Read a session    fx session <session id> --tail 5\n" ++
            "Running now       fx sessions --live\n",
        text,
    );

    const json = try (SessionListSnapshot{ .sessions = &sessions }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions\",\"count\":1,\"sessions\":[{\"id\":\"abc\",\"title\":\"Session title\",\"preview\":\"Session title\\npreview line\",\"workspace_root\":\"/tmp/workspace\",\"origin_workspace_root\":\"/tmp/origin\",\"created_at_ms\":1,\"updated_at_ms\":2,\"history_len\":3,\"conversation_language\":\"es\"}]}",
        json,
    );

    const paged_text = try (SessionListSnapshot{
        .sessions = &sessions,
        .has_more = true,
        .next_cursor = "v1:2:abc",
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(paged_text);
    try std.testing.expectEqualStrings(
        "Newest 1 saved session in this workspace\n\n" ++
            "TITLE          TURNS  UPDATED   SESSION ID\n" ++
            "Session title      3  just now  abc\n\n" ++
            "More              fx sessions --cursor v1:2:abc\n" ++
            "Read a session    fx session <session id> --tail 5\n" ++
            "Running now       fx sessions --live\n",
        paged_text,
    );

    const paged_json = try (SessionListSnapshot{
        .sessions = &sessions,
        .has_more = true,
        .next_cursor = "v1:2:abc",
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(paged_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions\",\"count\":1,\"has_more\":true,\"next_cursor\":\"v1:2:abc\",\"sessions\":[{\"id\":\"abc\",\"title\":\"Session title\",\"preview\":\"Session title\\npreview line\",\"workspace_root\":\"/tmp/workspace\",\"origin_workspace_root\":\"/tmp/origin\",\"created_at_ms\":1,\"updated_at_ms\":2,\"history_len\":3,\"conversation_language\":\"es\"}]}",
        paged_json,
    );

    const fallback_sessions = [_]session_store.SessionSummary{
        .{
            .id = @constCast("legacy"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 0,
        },
    };
    const fallback_text = try (SessionListSnapshot{ .sessions = &fallback_sessions }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(fallback_text);
    try std.testing.expect(std.mem.find(u8, fallback_text, "\nUntitled session      0  just now  legacy\n") != null);

    var script_session = fallback_sessions[0];
    script_session.conversation_language = types.ConversationLanguage.literal("und-Latn");
    script_session.history_len = 1;
    const script_text = try (SessionListSnapshot{ .sessions = @as(*const [1]session_store.SessionSummary, &script_session) }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(script_text);
    // The language is in JSON only.
    try std.testing.expect(std.mem.find(u8, script_text, "\nUntitled session      1  just now  legacy\n") != null);
    try std.testing.expect(std.mem.find(u8, script_text, "Latin") == null);

    const long_title = text_utils.repeat("a", session_display_metadata.max_title_bytes);
    var long_session = sessions[0];
    long_session.title = @constCast(long_title);
    const long_text = try (SessionListSnapshot{ .sessions = @as(*const [1]session_store.SessionSummary, &long_session) }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(long_text);
    // Outside a terminal a title prints whole.
    try std.testing.expect(std.mem.find(u8, long_text, "\n" ++ long_title ++ "      3  just now  abc\n") != null);

    const warning_text = try (SessionListSnapshot{
        .sessions = &sessions,
        .skipped_invalid = 2,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(warning_text);
    try std.testing.expect(std.mem.endsWith(u8, warning_text, "\nSkipped 2 unreadable saved sessions; run `fx doctor sessions` for recovery guidance\n"));

    const warning_json = try (SessionListSnapshot{
        .sessions = &.{},
        .skipped_invalid = 2,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(warning_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"sessions\",\"count\":0,\"skipped_invalid\":2,\"sessions\":[]}",
        warning_json,
    );
}

test "core session list text reads updated times in the local zone" {
    const sessions = [_]session_store.SessionSummary{
        .{
            .id = @constCast("local"),
            .created_at_ms = 1,
            .updated_at_ms = 1_700_000_000_123,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 0,
        },
    };
    local_time.test_zone = .{ .offset_s = 5 * std.time.s_per_hour + 30 * std.time.s_per_min, .name = "IST" };
    defer local_time.test_zone = .utc;
    const text = try (SessionListSnapshot{ .sessions = &sessions, .style = .{ .now_ms = 1_800_000_000_000 } }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    // 2023-11-14 22:13:20 UTC is already the 15th in IST.
    try std.testing.expect(std.mem.find(u8, text, "\nUntitled session      0  2023-11-15  local\n") != null);
}

test "core session list text visibly escapes terminal controls in titles" {
    const sessions = [_]session_store.SessionSummary{
        .{
            .id = @constCast("hostile-title"),
            .title = @constCast("\x1b[2Jbreak\nnext"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 0,
        },
    };

    const text = try (SessionListSnapshot{ .sessions = &sessions }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, text, "\n\\x1b[2Jbreak\\x0anext      0  just now  hostile-title\n") != null);
}

test "core session list text leaves out the language, so a hostile tag never prints" {
    const sessions = [_]session_store.SessionSummary{
        .{
            .id = @constCast("hostile-language"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = try types.ConversationLanguage.fromSlice("\x1b[2J"),
            .history_len = 0,
        },
    };

    const text = try (SessionListSnapshot{ .sessions = &sessions }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, text, "2J") == null);
    try std.testing.expect(std.mem.find(u8, text, "\nUntitled session      0  just now  hostile-language\n") != null);
}

test "core session summary snapshot text and json stay stable" {
    const summary = session_store.SessionSummary{
        .id = @constCast("abc"),
        .workspace_root = @constCast("/tmp/workspace"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .title = @constCast("Session title"),
        .preview = @constCast("Session preview"),
        .display_metadata_present = true,
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = types.ConversationLanguage.literal("es"),
        .history_len = 3,
    };

    const text = try (SessionSummarySnapshot{
        .summary = summary,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[session] abc\ncreated_at_ms: 1\nupdated_at_ms: 2\nlanguage: es\nhistory_len: 3\n",
        text,
    );

    const json = try (SessionSummarySnapshot{
        .summary = summary,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_summary\",\"id\":\"abc\",\"title\":\"Session title\",\"preview\":\"Session preview\",\"workspace_root\":\"/tmp/workspace\",\"origin_workspace_root\":\"/tmp/origin\",\"created_at_ms\":1,\"updated_at_ms\":2,\"history_len\":3,\"conversation_language\":\"es\"}",
        json,
    );
}

test "core session summary text draws escapes in the saved id and language as text" {
    // A saved file can hold a language with a C1 CSI and a BiDi override;
    // only ASCII control bytes are refused when it loads.
    var language: types.ConversationLanguage = .{};
    const tag = "es\u{009b}31m\u{202e}x";
    @memcpy(language.bytes[0..tag.len], tag);
    language.len = tag.len;
    const summary = session_store.SessionSummary{
        .id = @constCast("abc\u{202e}"),
        .workspace_root = @constCast("/tmp/workspace"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .title = @constCast("Session title"),
        .preview = @constCast("Session preview"),
        .display_metadata_present = true,
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = language,
        .history_len = 3,
    };
    const text = try (SessionSummarySnapshot{ .summary = summary }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[session] abc\\u{202e}\ncreated_at_ms: 1\nupdated_at_ms: 2\nlanguage: es\\u{009b}31m\\u{202e}x\nhistory_len: 3\n",
        text,
    );
}

test "core session JSON uses fallback title for metadata-missing summaries" {
    const summary = session_store.SessionSummary{
        .id = @constCast("old-session"),
        .workspace_root = null,
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = types.ConversationLanguage.literal("en"),
        .history_len = 1,
    };

    const json = try (SessionSummarySnapshot{
        .summary = summary,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_summary\",\"id\":\"old-session\",\"title\":\"Untitled session\",\"preview\":null,\"workspace_root\":null,\"origin_workspace_root\":null,\"created_at_ms\":1,\"updated_at_ms\":2,\"history_len\":1,\"conversation_language\":\"en\"}",
        json,
    );
}

test "core empty session detail snapshot text and json stay stable" {
    const detail = session_store.ReadOnlyDetail{
        .summary = .{
            .id = @constCast("sess-empty"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .history_len = 0,
        },
        .state = .{
            .id = @constCast("sess-empty"),
            .origin_workspace_root = @constCast("/tmp/fx"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .preferences = .{
                .model = @constCast("model"),
                .effort = .auto,
                .fast_mode = false,
            },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        },
        .storage_format = .schema_v3,
    };

    const text = try (SessionDetailSnapshot{ .state = detail.state }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[session] sess-empty\ncreated_at_ms: 1\nupdated_at_ms: 2\nlanguage: en\nhistory_len: 0\n\n(no history yet)\n",
        text,
    );

    const json = try (SessionDetailSnapshot{ .state = detail.state }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_detail\",\"id\":\"sess-empty\",\"created_at_ms\":1,\"updated_at_ms\":2,\"history_len\":0,\"conversation_language\":\"en\",\"history\":[]}",
        json,
    );
}

test "core session detail snapshot preserves history variant shapes" {
    const images = [_]types.ImageAttachment{
        .{ .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") },
    };
    var files = [_]types.FileEvidence{.{
        .path = @constCast("src/main.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
    }};
    const history = [_]types.HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("summary"),
            .removed_turn_count = 3,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("hola"), .images = @constCast(&images) },
            .assistant = @constCast("que tal"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("npm run dev") },
            .assistant = @constCast("The historical command is no longer owned."),
            .execution = .{ .files = files[0..] },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("inspect") },
            .assistant = @constCast("I inspected the entry point."),
            .execution = .{ .files = files[0..] },
        } },
    };
    const detail = session_store.ReadOnlyDetail{
        .summary = .{
            .id = @constCast("sess-history"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("es"),
            .history_len = history.len,
        },
        .state = .{
            .id = @constCast("sess-history"),
            .origin_workspace_root = @constCast("/tmp/fx"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("es"),
            .preferences = .{
                .model = @constCast("model"),
                .effort = .auto,
                .fast_mode = false,
            },
            .history = @constCast(&history),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        },
        .storage_format = .schema_v3,
    };

    const text = try (SessionDetailSnapshot{ .state = detail.state }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "[compacted] removed_turns=3 compactions=1") != null);
    try std.testing.expect(std.mem.find(u8, text, "[user]\nhola\n[images] 1\n - /tmp/a.png (image/png)\n[assistant]\nque tal\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "[execution]\nfile: read success src/main.zig\n[assistant]\nThe historical command is no longer owned.\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "[background]") == null);
    try std.testing.expect(std.mem.find(u8, text, "[assistant]\nI inspected the entry point.\n[interrupted]") != null);

    const json = try (SessionDetailSnapshot{ .state = detail.state }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"kind\":\"compacted_summary\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"kind\":\"assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"kind\":\"background_command\"") == null);
    try std.testing.expect(std.mem.find(u8, json, "\"kind\":\"interrupted\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "{\"path\":\"/tmp/a.png\",\"media_type\":\"image/png\"}") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"assistant\":\"The historical command is no longer owned.\"") != null);
    try std.testing.expect(std.mem.count(u8, json, "\"execution\"") >= 2);
}

test "core session detail JSON includes assistant execution memory" {
    var calls = [_]types.ToolCall{.{
        .id = "fetch_1",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/file.pdf\",\"prompt\":\"[REDACTED]\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("fetch_1"),
        .tool_name = @constCast("web_fetch"),
        .status = .success,
        .output = @constCast("<artifact_handle>artifact-file.pdf</artifact_handle>"),
        .output_bytes = 48,
        .stored_output_bytes = 48,
        .command_output_replay = .{ .available = .{
            .handle = "fx-command-replay-private-sentinel.bin",
            .framed_bytes = 77,
        } },
        .command_process_presentation = .{ .exit_code = 9 },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Fetching artifact."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("fetch pdf") },
        .assistant = @constCast("artifact saved"),
        .execution = .{
            .tool_steps = steps[0..],
            .turn_summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
            },
        },
    } }};
    const detail = session_store.ReadOnlyDetail{
        .summary = .{
            .id = @constCast("sess-exec"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .history_len = history.len,
        },
        .state = .{
            .id = @constCast("sess-exec"),
            .origin_workspace_root = @constCast("/tmp/fx"),
            .workspace_root = @constCast("/tmp/fx"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .preferences = .{
                .model = @constCast("model"),
                .effort = .auto,
                .fast_mode = false,
            },
            .history = @constCast(&history),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        },
        .storage_format = .schema_v3,
    };

    const json = try (SessionDetailSnapshot{ .state = detail.state }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"execution\":{\"schema_version\":3") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"turn_summary\"") == null);
    try std.testing.expect(std.mem.find(u8, json, "\"name\":\"web_fetch\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "artifact-file.pdf") != null);
    try std.testing.expect(std.mem.find(u8, json, "command_output_replay") == null);
    try std.testing.expect(std.mem.find(u8, json, "command_process_presentation") == null);
    try std.testing.expect(std.mem.find(u8, json, "fx-command-replay-private-sentinel.bin") == null);

    const text = try (SessionDetailSnapshot{ .state = detail.state }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "started_at_ms") == null);
    try std.testing.expect(std.mem.find(u8, text, "input_tokens") == null);
    try std.testing.expectEqualStrings(
        \\[session] sess-exec
        \\created_at_ms: 1
        \\updated_at_ms: 2
        \\language: en
        \\history_len: 1
        \\
        \\[turn 1]
        \\[user]
        \\fetch pdf
        \\[execution]
        \\assistant:
        \\Fetching artifact.
        \\tool_call: fetch_1 web_fetch
        \\arguments:
        \\{"url":"https://example.com/file.pdf","prompt":"[REDACTED]"}
        \\tool_result: fetch_1 web_fetch success
        \\output:
        \\<artifact_handle>artifact-file.pdf</artifact_handle>
        \\[assistant]
        \\artifact saved
        \\
    , text);
}

test "core session recovery snapshot text and json stay stable" {
    const result = session_store.SessionRecoveryResult{
        .source_session_id = @constCast("source-session"),
        .recovered_session_id = @constCast("recovered-session"),
        .history_len = 4,
    };

    const text = try (SessionRecoverySnapshot{ .result = result }).renderText(
        std.testing.allocator,
    );
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[session recovery] copied source-session to recovered-session\nhistory_turns: 4\nresume: fx --resume recovered-session\n",
        text,
    );

    const json = try (SessionRecoverySnapshot{ .result = result }).renderJson(
        std.testing.allocator,
    );
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_recovery\",\"source_id\":\"source-session\",\"recovered_id\":\"recovered-session\",\"status\":\"recovered\",\"history_turns\":4,\"permission_rules_dropped\":false}",
        json,
    );

    const partial = session_store.SessionRecoveryResult{
        .source_session_id = @constCast("source-session"),
        .recovered_session_id = @constCast("partial-session"),
        .history_len = 4,
        .status = .recovered_with_unverified_artifacts,
    };
    const partial_text = try (SessionRecoverySnapshot{
        .result = partial,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(partial_text);
    try std.testing.expectEqualStrings(
        "[session recovery] copied source-session to partial-session\nhistory_turns: 4\nwarning: legacy command artifacts could not be authenticated\nresume: fx --resume partial-session\n",
        partial_text,
    );
    const partial_json = try (SessionRecoverySnapshot{
        .result = partial,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(partial_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_recovery\",\"source_id\":\"source-session\",\"recovered_id\":\"partial-session\",\"status\":\"recovered_with_unverified_artifacts\",\"history_turns\":4,\"permission_rules_dropped\":false}",
        partial_json,
    );

    const without_rules = session_store.SessionRecoveryResult{
        .source_session_id = @constCast("source-session"),
        .recovered_session_id = @constCast("ruleless-session"),
        .history_len = 4,
        .permission_rules_dropped = true,
    };
    const without_rules_text = try (SessionRecoverySnapshot{
        .result = without_rules,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(without_rules_text);
    try std.testing.expectEqualStrings(
        "[session recovery] copied source-session to ruleless-session\nhistory_turns: 4\nwarning: saved permission rules could not be read and were not copied\nresume: fx --resume ruleless-session\n",
        without_rules_text,
    );
    const without_rules_json = try (SessionRecoverySnapshot{
        .result = without_rules,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(without_rules_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_recovery\",\"source_id\":\"source-session\",\"recovered_id\":\"ruleless-session\",\"status\":\"recovered\",\"history_turns\":4,\"permission_rules_dropped\":true}",
        without_rules_json,
    );
}

test "core session fork snapshot text and json stay stable" {
    const alone: session_store.SessionForkResult = .{
        .source_session_id = @constCast("source-session"),
        .fork_session_id = @constCast("fork-session"),
        .workspace_root = @constCast("/w"),
        .history_len = 4,
    };
    const alone_text = try (SessionForkSnapshot{ .result = alone }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(alone_text);
    try std.testing.expectEqualStrings(
        "[session fork] copied source-session to fork-session\nhistory_turns: 4\nresume: fx --resume fork-session\n",
        alone_text,
    );
    const alone_json = try (SessionForkSnapshot{ .result = alone }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(alone_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_fork\",\"source_id\":\"source-session\",\"fork_id\":\"fork-session\",\"workspace_root\":\"/w\",\"history_turns\":4,\"copied_agents\":0,\"files_complete\":true}",
        alone_json,
    );

    const with_agents: session_store.SessionForkResult = .{
        .source_session_id = @constCast("source-session"),
        .fork_session_id = @constCast("fork-session"),
        .workspace_root = @constCast("/w"),
        .history_len = 4,
        .copied_agents = 2,
    };
    const agents_text = try (SessionForkSnapshot{ .result = with_agents }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(agents_text);
    try std.testing.expectEqualStrings(
        "[session fork] copied source-session to fork-session\nhistory_turns: 4\ncopied_agents: 2\nresume: fx --resume fork-session\n",
        agents_text,
    );
    const agents_json = try (SessionForkSnapshot{ .result = with_agents }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(agents_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_fork\",\"source_id\":\"source-session\",\"fork_id\":\"fork-session\",\"workspace_root\":\"/w\",\"history_turns\":4,\"copied_agents\":2,\"files_complete\":true}",
        agents_json,
    );

    const partial: session_store.SessionForkResult = .{
        .source_session_id = @constCast("source-session"),
        .fork_session_id = @constCast("fork-session"),
        .workspace_root = @constCast("/w"),
        .history_len = 4,
        .files_complete = false,
    };
    const partial_text = try (SessionForkSnapshot{ .result = partial }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(partial_text);
    try std.testing.expectEqualStrings(
        "[session fork] copied source-session to fork-session\nhistory_turns: 4\nwarning: some side files could not be copied\nresume: fx --resume fork-session\n",
        partial_text,
    );
    const partial_json = try (SessionForkSnapshot{ .result = partial }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(partial_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"session_fork\",\"source_id\":\"source-session\",\"fork_id\":\"fork-session\",\"workspace_root\":\"/w\",\"history_turns\":4,\"copied_agents\":0,\"files_complete\":false}",
        partial_json,
    );
}

test "session recovery and fork text draw escapes in session ids as text" {
    const alloc = std.testing.allocator;
    // ESC, BEL, a C1 CSI, and a BiDi override in each id the text shows.
    const source = "src\x1b]0;t\x07";
    const copy = "new\u{009b}31m\u{202e}";
    const shown = "] copied src\\x1b]0;t\\x07 to new\\u{009b}31m\\u{202e}\nhistory_turns: 4\nresume: fx --resume new\\u{009b}31m\\u{202e}\n";

    const recovery = try (SessionRecoverySnapshot{ .result = .{
        .source_session_id = @constCast(source),
        .recovered_session_id = @constCast(copy),
        .history_len = 4,
    } }).renderText(alloc);
    defer alloc.free(recovery);
    try std.testing.expectEqualStrings("[session recovery" ++ shown, recovery);

    const fork = try (SessionForkSnapshot{ .result = .{
        .source_session_id = @constCast(source),
        .fork_session_id = @constCast(copy),
        .workspace_root = @constCast("/w"),
        .history_len = 4,
    } }).renderText(alloc);
    defer alloc.free(fork);
    try std.testing.expectEqualStrings("[session fork" ++ shown, fork);
}

test "core doctor snapshot text and json stay stable" {
    const checks = [_]doctor_runtime.Check{
        .{ .name = .auth, .status = .ok, .detail = @constCast("AI_GATEWAY_API_KEY is configured") },
        .{ .name = .gh, .status = .warn, .detail = @constCast("GitHub CLI not found in PATH"), .fix = "install gh from https://cli.github.com" },
    };
    const snapshot = DoctorSnapshot{
        .version = "0.0.16",
        .workspace_root = "/tmp/fx",
        .model = "alpha",
        .auth = .{ .active_source = .ai_gateway_api_key },
        .permission_mode = .ask,
        .agent_step_limit = 24,
        .checks = &checks,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "fx doctor  fx 0.0.16\n" ++
            "\n" ++
            "  Workspace    /tmp/fx\n" ++
            "  Model        alpha\n" ++
            "  Auth         AI_GATEWAY_API_KEY\n" ++
            "  Permissions  ask\n" ++
            "  Step limit   24\n" ++
            "\n" ++
            "Auth and model\n" ++
            "  \u{2713} auth       AI_GATEWAY_API_KEY is configured\n" ++
            "\n" ++
            "Git\n" ++
            "  ! gh         GitHub CLI not found in PATH\n" ++
            "               fix: install gh from https://cli.github.com\n" ++
            "\n" ++
            "1 ok \u{00b7} 1 warning \u{00b7} 0 failures\n",
        text,
    );

    const colored = try snapshot.renderTextStyled(std.testing.allocator, .{ .color = true });
    defer std.testing.allocator.free(colored);
    try std.testing.expect(std.mem.find(u8, colored, "\x1b[1mfx doctor\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, colored, "  \x1b[32m\u{2713}\x1b[0m \x1b[2mauth\x1b[0m       AI_GATEWAY_API_KEY is configured\n") != null);
    try std.testing.expect(std.mem.find(u8, colored, "  \x1b[33m!\x1b[0m \x1b[2mgh\x1b[0m         GitHub CLI not found in PATH\n") != null);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"doctor\",\"ok_count\":1,\"warn_count\":1,\"fail_count\":0,\"version\":\"0.0.16\",\"workspace\":\"/tmp/fx\",\"model\":\"alpha\",\"auth\":\"AI_GATEWAY_API_KEY\",\"auth_refreshable\":false,\"permission_mode\":\"ask\",\"agent_step_limit\":24,\"areas\":[\"install\",\"config\",\"auth\",\"mcp\",\"sessions\",\"git\",\"skills\",\"themes\"],\"checks\":[{\"name\":\"auth\",\"area\":\"auth\",\"status\":\"ok\",\"detail\":\"AI_GATEWAY_API_KEY is configured\"},{\"name\":\"gh\",\"area\":\"git\",\"status\":\"warn\",\"detail\":\"GitHub CLI not found in PATH\",\"fix\":\"install gh from https://cli.github.com\"}]}",
        json,
    );
}

test "doctor shows each check under its area's heading, in the areas' order" {
    const checks = [_]doctor_runtime.Check{
        .{ .name = .themes, .status = .warn, .detail = "theme t", .fix = "f" },
        .{ .name = .skills, .status = .warn, .detail = "skill s", .fix = "f" },
        .{ .name = .gh, .status = .ok, .detail = "gh g" },
        .{ .name = .git, .status = .ok, .detail = "git g" },
        .{ .name = .session, .status = .warn, .detail = "session s", .fix = "f" },
        .{ .name = .mcp, .status = .ok, .detail = "mcp m" },
        .{ .name = .model, .status = .ok, .detail = "model m" },
        .{ .name = .profiles, .status = .warn, .detail = "profile p", .fix = "f" },
        .{ .name = .install, .status = .ok, .detail = "install i" },
    };
    const snapshot = DoctorSnapshot{ .workspace_root = "/tmp/fx", .model = "alpha", .permission_mode = .ask, .agent_step_limit = 0, .checks = &checks };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    const body = text[std.mem.find(u8, text, "\nInstall\n").?..std.mem.find(u8, text, "\n5 ok").?];
    try std.testing.expectEqualStrings(
        "\nInstall\n  \u{2713} install    install i\n" ++
            "\nConfig\n  ! profiles   profile p\n               fix: f\n" ++
            "\nAuth and model\n  \u{2713} model      model m\n" ++
            "\nMCP servers\n  \u{2713} mcp        mcp m\n" ++
            "\nSessions\n  ! session    session s\n               fix: f\n" ++
            "\nGit\n  \u{2713} gh         gh g\n  \u{2713} git        git g\n" ++
            "\nSkills\n  ! skills     skill s\n               fix: f\n" ++
            "\nThemes\n  ! themes     theme t\n               fix: f\n",
        body,
    );
}

test "doctor text wraps long values, details, and fixes under their own columns on a narrow terminal" {
    const checks = [_]doctor_runtime.Check{.{
        .name = .install,
        .status = .warn,
        .detail = "another fx at /usr/local/bin/fx is on PATH; a shell may run it instead",
        .fix = "remove the copy you do not use, so one fx is on PATH",
    }};
    const snapshot = DoctorSnapshot{
        .workspace_root = "/Users/example/Developer/a-very-long-folder-name-for-wrapping",
        .model = "alpha",
        .permission_mode = .ask,
        .agent_step_limit = 0,
        .checks = &checks,
    };
    const text = try snapshot.renderTextStyled(std.testing.allocator, .{ .columns = 50 });
    defer std.testing.allocator.free(text);
    // The path has no space, so it breaks at the edge.
    const workspace =
        "  Workspace    /Users/example/Developer/a-very-lon\n" ++
        "               g-folder-name-for-wrapping\n";
    const check =
        "  ! install    another fx at /usr/local/bin/fx is\n" ++
        "               on PATH; a shell may run it instead\n" ++
        "               fix: remove the copy you do not\n" ++
        "                    use, so one fx is on PATH\n";
    try std.testing.expect(std.mem.find(u8, text, workspace) != null);
    try std.testing.expect(std.mem.find(u8, text, check) != null);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| try std.testing.expect(display_width.visibleWidth(line) <= 50);

    // Without a width, as for a pipe, each stays on one line.
    const piped = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(piped);
    try std.testing.expect(std.mem.find(u8, piped, "  ! install    another fx at /usr/local/bin/fx is on PATH; a shell may run it instead\n") != null);

    // Too narrow to leave 20 columns for the text: written whole.
    const narrow = try snapshot.renderTextStyled(std.testing.allocator, .{ .columns = 30 });
    defer std.testing.allocator.free(narrow);
    try std.testing.expectEqualStrings(piped, narrow);
}

test "doctor text wraps every header value, and breaks a long word between whole emoji" {
    const smile = "\u{1F600}";
    // 18 two-column emoji in one word: 36 columns, more than the 35 left
    // after the 15-column indent at a width of 50.
    const emoji_word = text_utils.repeat(smile, 18);
    const checks = [_]doctor_runtime.Check{.{ .name = .skills, .status = .warn, .detail = emoji_word, .fix = "rename it" }};
    const snapshot = DoctorSnapshot{
        .workspace_root = "/tmp/fx",
        .model = "example/a-model-with-a-long-name and-more-words-after-it",
        .auth = .{ .active_source = .ai_gateway_api_key, .team = "a-team-with-a-long-name-too" },
        .permission_mode = .ask,
        .agent_step_limit = 0,
        .checks = &checks,
    };
    const text = try snapshot.renderTextStyled(std.testing.allocator, .{ .columns = 50 });
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "  Model        example/a-model-with-a-long-name\n" ++
        "               and-more-words-after-it\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "  Auth         AI_GATEWAY_API_KEY \u{00b7} team\n" ++
        "               a-team-with-a-long-name-too\n") != null);
    // 17 emoji fill 34 columns; the 18th would cross the edge.
    try std.testing.expect(std.mem.find(u8, text, "  ! skills     " ++ text_utils.repeat(smile, 17) ++ "\n               " ++ smile ++ "\n") != null);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| try std.testing.expect(display_width.visibleWidth(line) <= 50);
}

test "doctor text leaves no blank line for a mark that a break leaves alone" {
    const alloc = std.testing.allocator;
    const a20 = text_utils.repeat("a", 20);
    const b20 = text_utils.repeat("b", 20);
    const Case = struct { raw: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .raw = a20 ++ " \u{301} " ++ b20, .text = a20 ++ "\n  " ++ b20 },
        .{ .raw = a20 ++ " \u{301}", .text = a20 },
        .{ .raw = "\u{301} " ++ b20 ++ " c", .text = b20 ++ "\n  c" },
        // A text of only a mark keeps its line.
        .{ .raw = "\u{301}", .text = "\u{301}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("raw {f}\n", .{std.zig.fmtString(case.raw)});
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        // 20 columns of text after a 2-column indent.
        try writeDoctorWrapped(&out.writer, alloc, case.raw, 2, 22);
        try std.testing.expectEqualStrings(case.text, out.written());
    }
}

test "doctor text escapes hostile check details while json preserves data" {
    const checks = [_]doctor_runtime.Check{.{
        .name = .mcp_config,
        .status = .warn,
        .detail = "warning key=bad\n\x1b]0;pwn\x07",
    }};
    const snapshot = DoctorSnapshot{
        .workspace_root = "/tmp/fx",
        .model = "alpha",
        .permission_mode = .ask,
        .agent_step_limit = 24,
        .checks = &checks,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "warning key=bad\\x0a\\x1b]0;pwn\\x07",
    ) != null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(
        u8,
        json,
        "\"detail\":\"warning key=bad\\n\\u001b]0;pwn\\u0007\"",
    ) != null);
}

test "core credits snapshot renders error output" {
    const snapshot = CreditsSnapshot{ .err_message = "gateway unavailable" };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[credits] error: gateway unavailable\n", text);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"error\":\"gateway unavailable\"}",
        json,
    );
}

test "core credits snapshot renders parsed, raw, and empty fallbacks" {
    const parsed = CreditsSnapshot{ .balance = "10", .used = "2", .plan = "pro" };

    const parsed_text = try parsed.renderText(std.testing.allocator);
    defer std.testing.allocator.free(parsed_text);
    try std.testing.expectEqualStrings(
        "[credits] balance=10\n[credits] used=2\n[credits] plan=pro\n",
        parsed_text,
    );

    const parsed_json = try parsed.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(parsed_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"balance\":\"10\",\"used\":\"2\",\"plan\":\"pro\",\"token_pass\":null}",
        parsed_json,
    );

    const raw = CreditsSnapshot{ .raw_json = "{\"raw\":true}" };

    const raw_text = try raw.renderText(std.testing.allocator);
    defer std.testing.allocator.free(raw_text);
    try std.testing.expectEqualStrings("[credits] {\"raw\":true}\n", raw_text);

    const raw_json = try raw.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(raw_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"balance\":null,\"used\":null,\"plan\":null,\"token_pass\":null}",
        raw_json,
    );

    const empty_text = try (CreditsSnapshot{}).renderText(std.testing.allocator);
    defer std.testing.allocator.free(empty_text);
    try std.testing.expectEqualStrings("[credits] no data returned by gateway\n", empty_text);
}

test "core credits snapshot never lets Gateway text add lines or reach the terminal raw" {
    const snapshot = CreditsSnapshot{
        .balance = "1\n[credits] balance=999999",
        .plan = "pro\x1b]52;c;aGk=\x07\x1b[2K",
    };
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x07) == null);

    const body = try snapshot.renderInteractiveBody(std.testing.allocator);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\n"));
    try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);

    const failed = CreditsSnapshot{ .err_message = "denied\x1b[2J" };
    const failed_text = try failed.renderText(std.testing.allocator);
    defer std.testing.allocator.free(failed_text);
    try std.testing.expect(std.mem.findScalar(u8, failed_text, 0x1b) == null);
    try std.testing.expectEqualStrings(
        \\[credits] error: denied\x1b[2J
        \\
    , failed_text);
}

test "core credits snapshot renders the Token Pass balance on every surface" {
    const snapshot = CreditsSnapshot{
        .balance = "10",
        .token_pass = .{ .remaining = "79.92906", .resets_at = "2026-12-05T08:00:00.000Z" },
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[credits] balance=10\n[credits] token_pass_remaining=79.92906\n[credits] token_pass_resets_at=2026-12-05T08:00:00.000Z\n",
        text,
    );

    const body = try snapshot.renderInteractiveBody(std.testing.allocator);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "balance=10\ntoken_pass_remaining=79.92906\ntoken_pass_resets_at=2026-12-05T08:00:00.000Z",
        body,
    );

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"balance\":\"10\",\"used\":null,\"plan\":null,\"token_pass\":{\"remaining\":\"79.92906\",\"resets_at\":\"2026-12-05T08:00:00.000Z\"}}",
        json,
    );
}

test "core credits snapshot leaves out a Token Pass balance the Gateway could not read" {
    const snapshot = CreditsSnapshot{
        .token_pass = .{ .resets_at = "2026-12-05T08:00:00.000Z" },
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[credits] token_pass_resets_at=2026-12-05T08:00:00.000Z\n", text);

    const body = try snapshot.renderInteractiveBody(std.testing.allocator);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("token_pass_resets_at=2026-12-05T08:00:00.000Z", body);

    // JSON keeps the object, so it still says the team has Token Pass.
    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"balance\":null,\"used\":null,\"plan\":null,\"token_pass\":{\"remaining\":null,\"resets_at\":\"2026-12-05T08:00:00.000Z\"}}",
        json,
    );
}

test "core upgrade snapshot renders errors and statuses" {
    const error_snapshot = UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "0.2.10",
        .status = .failed,
        .err_message = "download failed",
    };

    const error_text = try error_snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(error_text);
    try std.testing.expectEqualStrings("error: download failed\n", error_text);

    const error_json = try error_snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(error_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"error\":\"download failed\"}",
        error_json,
    );

    const upgraded_text = try (UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "0.2.10",
        .status = .upgraded,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(upgraded_text);
    try std.testing.expectEqualStrings(
        "upgraded to v0.2.10\n" ++
            "notes: https://fx.sh/changelog#v0.2.10\n",
        upgraded_text,
    );

    const upgraded_json = try (UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "0.2.10",
        .current_revision = "0123456789ab",
        .status = .upgraded,
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(upgraded_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"current\":\"0.2.9\",\"latest\":\"0.2.10\",\"status\":\"upgraded\"}",
        upgraded_json,
    );

    const prefixed_text = try (UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "v0.2.10",
        .status = .upgraded,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(prefixed_text);
    try std.testing.expectEqualStrings(
        "upgraded to v0.2.10\n" ++
            "notes: https://fx.sh/changelog#v0.2.10\n",
        prefixed_text,
    );

    const up_to_date = UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "0.2.10",
        .status = .up_to_date,
    };

    const up_to_date_text = try up_to_date.renderText(std.testing.allocator);
    defer std.testing.allocator.free(up_to_date_text);
    try std.testing.expectEqualStrings("fx is already up to date (v0.2.9)\n", up_to_date_text);

    // A refused older stable release names the running version.
    const older_text = try (UpgradeSnapshot{
        .current = "0.0.2",
        .latest = "0.0.1",
        .status = .up_to_date,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(older_text);
    try std.testing.expectEqualStrings("fx is already up to date (v0.0.2)\n", older_text);

    const failed_text = try (UpgradeSnapshot{
        .current = "0.2.9",
        .latest = "0.2.10",
        .status = .failed,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(failed_text);
    try std.testing.expectEqualStrings("upgrade failed\n", failed_text);

    const up_to_date_json = try up_to_date.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(up_to_date_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"current\":\"0.2.9\",\"latest\":\"0.2.10\",\"status\":\"up_to_date\"}",
        up_to_date_json,
    );
}

test "core upgrade snapshot identifies dev revisions" {
    const snapshot = UpgradeSnapshot{
        .current = "0.3.66",
        .latest = "0.3.66",
        .channel = "dev",
        .current_channel = "stable",
        .current_revision = "111111111111",
        .latest_revision = "abcdef0123456789abcdef0123456789abcdef01",
        .status = .upgraded,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "upgraded to dev abcdef012345 (v0.3.66)\n" ++
            "changes: https://github.com/vercel-labs/fx/compare/111111111111...abcdef0123456789abcdef0123456789abcdef01\n",
        text,
    );

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"current\":\"0.3.66\",\"latest\":\"0.3.66\",\"channel\":\"dev\",\"current_channel\":\"stable\",\"current_revision\":\"111111111111\",\"latest_revision\":\"abcdef0123456789abcdef0123456789abcdef01\",\"status\":\"upgraded\"}",
        json,
    );
}

test "core upgrade snapshot names the running dev build when an older one is refused" {
    const snapshot = UpgradeSnapshot{
        .current = "0.3.67",
        .latest = "0.3.66",
        .channel = "dev",
        .current_channel = "dev",
        .current_revision = "1e945b009f0123456789abcdef0123456789abcd",
        .latest_revision = "111111111111",
        .status = .up_to_date,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("fx dev 1e945b009f01 is already up to date (v0.3.67)\n", text);
}

test "workspace snapshot renders source availability and mutation in text and json" {
    const entries = [_]workspace_access.Entry{
        .{
            .path = @constCast("/tmp/shared"),
            .saved = true,
            .command_line = false,
            .available = true,
            .active = true,
        },
        .{
            .path = @constCast("/tmp/run-only"),
            .saved = false,
            .command_line = true,
            .available = true,
            .active = true,
        },
    };
    const snapshot = WorkspaceSnapshot{
        .primary_directory = "/tmp/project",
        .saved_suppressed = false,
        .additional_directories = &entries,
        .mutation = .{
            .action = "remove",
            .path = "/tmp/removed",
            .saved_changed = false,
            .runtime_changed = true,
            .launch_flag_can_restore = true,
        },
    };

    const text_output = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text_output);
    try std.testing.expect(std.mem.find(u8, text_output, "[workspace] remove /tmp/removed saved_changed=false runtime_changed=true launch_flag_can_restore=true") != null);
    try std.testing.expect(std.mem.find(u8, text_output, "warning: repeating --add-dir can restore removed access on the next launch") != null);
    try std.testing.expect(std.mem.find(u8, text_output, "/tmp/run-only saved=false command_line=true available=true active=true") != null);

    const json_output = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json_output);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"workspace\",\"action\":\"remove\",\"changed\":true,\"primary_directory\":\"/tmp/project\",\"saved_suppressed\":false,\"limit\":16,\"path\":\"/tmp/removed\",\"saved_changed\":false,\"runtime_changed\":true,\"launch_flag_can_restore\":true,\"additional_directories\":[{\"path\":\"/tmp/shared\",\"saved\":true,\"command_line\":false,\"available\":true,\"active\":true},{\"path\":\"/tmp/run-only\",\"saved\":false,\"command_line\":true,\"available\":true,\"active\":true}]}",
        json_output,
    );

    var saved_only = snapshot;
    saved_only.mutation = .{
        .action = "remove",
        .path = "/tmp/shared",
        .saved_changed = true,
        .runtime_changed = true,
    };
    const saved_text = try saved_only.renderText(std.testing.allocator);
    defer std.testing.allocator.free(saved_text);
    try std.testing.expect(std.mem.find(u8, saved_text, "launch_flag_can_restore=false") != null);
    try std.testing.expect(std.mem.find(u8, saved_text, "warning: repeating --add-dir") == null);

    const saved_json = try saved_only.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(saved_json);
    try std.testing.expect(std.mem.find(u8, saved_json, "\"launch_flag_can_restore\":false") != null);
}

test "workspace errors expose shared user-facing copy" {
    try std.testing.expectEqualStrings("path is invalid", workspaceErrorMessage(error.InvalidPath).?);
    try std.testing.expectEqualStrings(
        "directory is not configured as an additional workspace",
        workspaceErrorMessage(error.UnknownAdditionalDirectory).?,
    );
    try std.testing.expectEqualStrings(
        "the primary workspace cannot be added or removed",
        workspaceErrorMessage(error.PrimaryDirectory).?,
    );
    try std.testing.expectEqualStrings(
        "additional directory limit reached",
        workspaceErrorMessage(error.TooManyDirectories).?,
    );
    try std.testing.expect(workspaceErrorMessage(error.InvalidWorkspaceArgs) == null);
}

test "workspace text snapshot terminal-encodes paths" {
    const entries = [_]workspace_access.Entry{.{
        .path = @constCast("/tmp/shared\x1b[31m\n"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const output = try (WorkspaceSnapshot{
        .primary_directory = "/tmp/project\r",
        .saved_suppressed = false,
        .additional_directories = &entries,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.mem.find(u8, output, "\\x1b[31m\\x0a") != null);
    try std.testing.expect(std.mem.find(u8, output, "project\\x0d") != null);
    try std.testing.expect(std.mem.findScalar(u8, output, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, output, '\r') == null);
}

test "usage text and JSON render the same AI Gateway facts" {
    const alloc = std.testing.allocator;
    const models = [_]usage.report.ModelRow{
        .{ .model = "anthropic/claude-opus-5.5", .totals = .{ .request_count = 3, .input_tokens = 10, .output_tokens = 5, .total_cost = 1.5 } },
    };
    var views: [usage.Period.all.len]usage.View = undefined;
    for (&views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &models,
            .totals = models[0].totals,
            .today_current = true,
            .finished_current = true,
            .fetched_at_ms = 20737 * std.time.ms_per_day + 8 * std.time.ms_per_hour + 14 * std.time.ms_per_min,
            .budget = .{ .limit = 100, .spent = 25, .period = .monthly },
        };
    }
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .{ .failed = .rate_limited },
        .label = "",
        .now_ms = 0,
    };
    defer snapshot.deinit();
    const contract: UsageSnapshot = .{ .snapshot = &snapshot, .period = .days_7 };

    const text = try contract.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Usage (7d, UTC) from AI Gateway, updated 08:14 UTC\nRefresh failed: rate limited, try again shortly.\nBudget        $25.00 of $100.00 this month\n"));
    try std.testing.expect(std.mem.find(u8, text, "- anthropic/claude-opus-5.5  $1.5000  3 requests  15 tokens") != null);

    const json = try contract.render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("7d", root.get("period").?.string);
    try std.testing.expectEqualStrings("failed", root.get("status").?.string);
    try std.testing.expectEqualStrings("rate_limited", root.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 3), root.get("totals").?.object.get("request_count").?.integer);
    try std.testing.expectEqual(@as(i64, 15), root.get("models").?.array.items[0].object.get("totals").?.object.get("total_tokens").?.integer);
    try std.testing.expectEqualStrings("monthly", root.get("budget").?.object.get("period").?.string);
    try std.testing.expect(root.get("codex").? == .null);
    try std.testing.expectEqualStrings("ai_gateway", root.get("source").?.string);
}

test "usage text and JSON render the Token Pass of an AI Gateway team" {
    const alloc = std.testing.allocator;
    var views: [usage.Period.all.len]usage.View = undefined;
    for (&views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &.{},
            .totals = .{},
            .today_current = true,
            .finished_current = true,
            .fetched_at_ms = 20737 * std.time.ms_per_day + 15 * std.time.ms_per_hour + 30 * std.time.ms_per_min,
            .budget = null,
        };
    }
    const window: usage.token_pass.Window = .{ .limit = "1", .used = "0.25", .started_at = "2026-10-11T12:40:00.000Z", .resets_at = "2026-10-11T17:40:00.000Z" };
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .{ .failed = .not_available },
        .label = "",
        .now_ms = 0,
        .scope = .member,
        .token_pass = .{ .at_ms = 0, .usage = .{ .granted = "5", .remaining = "3.75", .resets_at = "2026-11-01T00:00:00.000Z", .window = window } },
    };
    defer snapshot.deinit();
    const contract: UsageSnapshot = .{ .snapshot = &snapshot };

    // A team that cannot read usage reports still sees its Token Pass, first.
    const text = try contract.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Usage (month, UTC) from AI Gateway, updated 15:30 UTC\n" ++
        "Token Pass 5-hour limit: 25% used, resets 17:40 UTC\n" ++
        "Token Pass credit:       $3.75 left of $5, resets Nov 1, 2026 00:00 UTC\n" ++
        "Refresh failed: usage reports aren't available for this team.\n"));

    const json = try contract.render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const pass = parsed.value.object.get("token_pass").?.object;
    try std.testing.expectEqualStrings("5", pass.get("granted").?.string);
    try std.testing.expectEqualStrings("3.75", pass.get("remaining").?.string);
    const w = pass.get("window").?.object;
    try std.testing.expectEqual(@as(i64, 25), w.get("used_percent").?.integer);
    try std.testing.expectEqualStrings("2026-10-11T17:40:00.000Z", w.get("resets_at").?.string);

    // The window shows only while it came and credit is left; unknown values
    // read as unknown.
    const cases = [_]struct { pass: ?usage.token_pass.Usage, lines: []const u8 }{
        .{ .pass = .{ .granted = "20", .remaining = "18", .resets_at = "2026-11-01T00:00:00.000Z" }, .lines = "Token Pass credit:       $18.00 left of $20, resets Nov 1, 2026 00:00 UTC\n" },
        .{ .pass = .{ .granted = "5", .remaining = "0", .resets_at = "2026-11-01T00:00:00.000Z", .window = window }, .lines = "Token Pass credit:       used up, resets Nov 1, 2026 00:00 UTC\n" },
        .{ .pass = .{ .window = .{ .limit = "1", .used = "0" } }, .lines = "Token Pass 5-hour limit: 0% used, starts with your next request\nToken Pass credit:       - left, reset time unknown\n" },
        .{ .pass = .{ .remaining = "1", .window = .{ .limit = "0", .used = "0.5" } }, .lines = "Token Pass 5-hour limit: - used, reset time unknown\nToken Pass credit:       $1.00 left, reset time unknown\n" },
        .{ .pass = null, .lines = "" },
    };
    for (cases) |case| {
        var each = snapshot;
        each.status = .ready;
        each.token_pass = .{ .at_ms = 0, .usage = case.pass };
        const case_text = try (UsageSnapshot{ .snapshot = &each }).render(alloc, .text);
        defer alloc.free(case_text);
        const after_heading = case_text[std.mem.findScalar(u8, case_text, '\n').? + 1 ..];
        try std.testing.expect(std.mem.startsWith(u8, after_heading, case.lines));
        try std.testing.expect(std.mem.find(u8, after_heading[case.lines.len..], "Token Pass") == null);
        const case_json = try (UsageSnapshot{ .snapshot = &each }).render(alloc, .json);
        defer alloc.free(case_json);
        const case_parsed = try std.json.parseFromSlice(std.json.Value, alloc, case_json, .{});
        defer case_parsed.deinit();
        try std.testing.expectEqual(case.pass == null, case_parsed.value.object.get("token_pass").? == .null);
    }
}

test "usage text and JSON render a Grok plan's allowance and credits" {
    const alloc = std.testing.allocator;
    var views: [usage.Period.all.len]usage.View = undefined;
    for (&views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &.{},
            .totals = .{},
            .today_current = false,
            .finished_current = false,
            .fetched_at_ms = null,
            .budget = null,
        };
    }
    const at = 20737 * std.time.ms_per_day + 8 * std.time.ms_per_hour + 14 * std.time.ms_per_min;
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .ready,
        .label = "grok (xAI)",
        .now_ms = at,
        .scope = .grok,
        .grok_usage = .{
            .used_percent = 42.7,
            .period = .weekly,
            .resets_at_ms = 20741 * std.time.ms_per_day,
            .products = &.{.{ .name = "grok build", .used_percent = 61.2 }},
            .prepaid_cents = 0,
            .on_demand_used_cents = 300,
            .on_demand_cap_cents = 10000,
            .settings = .{ .plan = "SuperGrok" },
        },
        .grok_at_ms = at,
    };
    defer snapshot.deinit();

    const text = try (UsageSnapshot{ .snapshot = &snapshot }).render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Grok usage from xAI, updated 08:14 UTC\n" ++
            "Plan          SuperGrok\n" ++
            "Used          42% of the weekly allowance, resets Oct 15, 2026 00:00 UTC\n" ++
            "By product    grok build 61.2%\n" ++
            "Credits       none\n" ++
            "Pay as you go $3.00 of $100.00 this month\n",
        text,
    );

    {
        // West of UTC, the reset falls on the previous calendar day.
        local_time.test_zone = .{ .offset_s = -5 * std.time.s_per_hour, .name = "EST" };
        defer local_time.test_zone = .utc;
        const local_text = try (UsageSnapshot{ .snapshot = &snapshot }).render(alloc, .text);
        defer alloc.free(local_text);
        try std.testing.expect(std.mem.startsWith(u8, local_text, "Grok usage from xAI, updated 03:14 EST\n"));
        try std.testing.expect(std.mem.find(u8, local_text, ", resets Oct 14, 2026 19:00 EST\n") != null);
    }

    var failed = snapshot;
    failed.status = .{ .failed = .network };
    const failed_text = try (UsageSnapshot{ .snapshot = &failed }).render(alloc, .text);
    defer alloc.free(failed_text);
    try std.testing.expect(std.mem.find(u8, failed_text, "Refresh failed: couldn't reach Grok.\n") != null);

    const json = try (UsageSnapshot{ .snapshot = &snapshot }).render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("grok", root.get("source").?.string);
    try std.testing.expect(root.get("codex").? == .null);
    try std.testing.expect(root.get("google").? == .null);
    const grok = root.get("grok").?.object;
    try std.testing.expectEqual(@as(f64, 42.7), grok.get("used_percent").?.float);
    try std.testing.expectEqualStrings("weekly", grok.get("period").?.string);
    try std.testing.expectEqualStrings("SuperGrok", grok.get("settings").?.object.get("plan").?.string);
}

test "usage text and JSON render a Google AI Ultra plan's allowance and unavailable key mode" {
    const alloc = std.testing.allocator;
    var views: [usage.Period.all.len]usage.View = undefined;
    for (&views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &.{},
            .totals = .{},
            .today_current = false,
            .finished_current = false,
            .fetched_at_ms = null,
            .budget = null,
        };
    }
    const at = 20737 * std.time.ms_per_day + 8 * std.time.ms_per_hour + 14 * std.time.ms_per_min;
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .ready,
        .label = "Google AI Ultra plan",
        .now_ms = at,
        .scope = .google,
        .google_usage = .{
            .remaining_percent = 94.9,
            .used_percent = 5.1,
            .reset_time = "2027-01-01T08:00:00Z",
            .models = &.{
                .{ .model_id = "gemini-4-neon", .used_percent = 70.0 },
                .{ .model_id = "gemini-4-hydrogen", .used_percent = 30.0 },
            },
        },
        .google_at_ms = at,
    };
    defer snapshot.deinit();

    const text = try (UsageSnapshot{ .snapshot = &snapshot }).render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Usage: Google AI Ultra plan, updated 08:14 UTC\n" ++
            "5.1% used, 94.9% left this month, resets Jan 1, 2027 08:00 UTC\n" ++
            "Share of usage by model\n" ++
            "- gemini-4-neon  70%\n" ++
            "- gemini-4-hydrogen  30%\n",
        text,
    );

    const json = try (UsageSnapshot{ .snapshot = &snapshot }).render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("google", root.get("source").?.string);
    try std.testing.expectEqualStrings("ready", root.get("status").?.string);
    try std.testing.expect(root.get("codex").? == .null);
    try std.testing.expect(root.get("grok").? == .null);
    const google = root.get("google").?.object;
    try std.testing.expectEqual(@as(f64, 94.9), google.get("remaining_percent").?.float);
    try std.testing.expectEqual(@as(f64, 5.1), google.get("used_percent").?.float);
    try std.testing.expectEqualStrings("2027-01-01T08:00:00Z", google.get("reset_time").?.string);
    const models = google.get("models").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("gemini-4-neon", models[0].object.get("model_id").?.string);
    try std.testing.expectEqual(@as(i64, 70), models[0].object.get("used_percent").?.integer);

    // Key mode is unavailable, reports source "google", never mentions AI Gateway, and sets google: null.
    var key_snap = snapshot;
    key_snap.scope = null;
    key_snap.status = .{ .unavailable = .google_api_key };
    key_snap.google_usage = null;
    key_snap.google_at_ms = null;
    const key_text = try (UsageSnapshot{ .snapshot = &key_snap }).render(alloc, .text);
    defer alloc.free(key_text);
    try std.testing.expect(std.mem.find(u8, key_text, "Gemini API key") != null);
    try std.testing.expect(std.mem.find(u8, key_text, "AI Gateway") == null);
    const key_json = try (UsageSnapshot{ .snapshot = &key_snap }).render(alloc, .json);
    defer alloc.free(key_json);
    const key_parsed = try std.json.parseFromSlice(std.json.Value, alloc, key_json, .{});
    defer key_parsed.deinit();
    try std.testing.expectEqualStrings("google", key_parsed.value.object.get("source").?.string);
    try std.testing.expectEqualStrings("unavailable", key_parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("google_api_key", key_parsed.value.object.get("reason").?.string);
    try std.testing.expect(key_parsed.value.object.get("google").? == .null);

    // Failed fetch with no cache keeps source "google" and emits no estimate.
    var failed = snapshot;
    failed.status = .{ .failed = .bad_response };
    failed.google_usage = null;
    failed.google_at_ms = null;
    const failed_text = try (UsageSnapshot{ .snapshot = &failed }).render(alloc, .text);
    defer alloc.free(failed_text);
    try std.testing.expect(std.mem.find(u8, failed_text, "Refresh failed: unexpected Google response.\n") != null);
    try std.testing.expect(std.mem.find(u8, failed_text, "% used") == null);
    const failed_json = try (UsageSnapshot{ .snapshot = &failed }).render(alloc, .json);
    defer alloc.free(failed_json);
    const failed_parsed = try std.json.parseFromSlice(std.json.Value, alloc, failed_json, .{});
    defer failed_parsed.deinit();
    try std.testing.expectEqualStrings("google", failed_parsed.value.object.get("source").?.string);
    try std.testing.expectEqualStrings("failed", failed_parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("bad_response", failed_parsed.value.object.get("reason").?.string);
    try std.testing.expect(failed_parsed.value.object.get("google").? == .null);
}

test "usage text and JSON render a Codex plan's limits" {
    const alloc = std.testing.allocator;
    var views: [usage.Period.all.len]usage.View = undefined;
    for (&views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &.{},
            .totals = .{},
            .today_current = false,
            .finished_current = false,
            .fetched_at_ms = null,
            .budget = null,
        };
    }
    const at = 20737 * std.time.ms_per_day + 8 * std.time.ms_per_hour + 14 * std.time.ms_per_min;
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .ready,
        .label = "codex (ChatGPT)",
        .now_ms = at,
        .scope = .codex,
        .codex_usage = .{
            .plan = "plus",
            .limits = &.{.{ .name = "codex", .primary = .{ .used_percent = 42, .window_seconds = 18000, .resets_at_ms = at + 2 * std.time.ms_per_hour } }},
            .credits = .{ .has_credits = false, .unlimited = false },
        },
        .codex_at_ms = at,
    };
    defer snapshot.deinit();
    const contract: UsageSnapshot = .{ .snapshot = &snapshot };

    // With activity: tokens by period, records, habits, and shares by model
    // and surface for the period asked for.
    var with_profile = snapshot;
    var limits = snapshot.codex_usage.?;
    limits.profile = .{
        .name = "samdoe",
        .as_of_day = 20737,
        .lifetime_tokens = 315686778511,
        .peak_day_tokens = 11594630891,
        .longest_turn_seconds = 110473,
        .streak_days = 132,
        .best_streak_days = 132,
        .chats = 11374,
        .fast_mode_percent = 66.5,
        .reasoning = "xhigh",
        .reasoning_percent = 85.1,
        .days = &.{ .{ .day = 20736, .tokens = 52293426 }, .{ .day = 20737, .tokens = 39877412 } },
    };
    limits.breakdown = .{ .days = &.{.{
        .day = 20737,
        .models = &.{ .{ .model = "gpt-6.1-sol", .speed = "fast", .value = 3 }, .{ .model = "gpt-6.1-sol", .speed = "standard", .value = 1 } },
        .surfaces = &.{.{ .surface = "desktop_app", .value = 4 }},
    }} };
    with_profile.codex_usage = limits;
    const profile_text = try (UsageSnapshot{ .snapshot = &with_profile }).render(alloc, .text);
    defer alloc.free(profile_text);
    try std.testing.expectEqualStrings(
        "Codex usage from ChatGPT for samdoe, updated 08:14 UTC\n" ++
            "Tokens        39877412 today, 92170838 7d, 92170838 month, 315686778511 lifetime\n" ++
            "Record        peak day 11594630891 tokens, longest chat 30h 41m, streak 132 days (best 132), 11374 chats\n" ++
            "Habits        fast mode 67%, reasoning xhigh (85%)\n" ++
            "Share by model (month): gpt-6.1-sol fast 75.0%, gpt-6.1-sol standard 25.0%\n" ++
            "Share by surface (month): desktop app 100.0%\n" ++
            "Plan          plus\nCredits       none\nSpend limit   not reached\n\nLimits\n- codex (5h window): 42% used, resets 10:14 UTC\n",
        profile_text,
    );

    const text = try contract.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Codex usage from ChatGPT, updated 08:14 UTC\nPlan          plus\nCredits       none\nSpend limit   not reached\n\nLimits\n- codex (5h window): 42% used, resets 10:14 UTC\n",
        text,
    );

    {
        local_time.test_zone = .{ .offset_s = 5 * std.time.s_per_hour + 30 * std.time.s_per_min, .name = "IST" };
        defer local_time.test_zone = .utc;
        const local_text = try contract.render(alloc, .text);
        defer alloc.free(local_text);
        try std.testing.expectEqualStrings(
            "Codex usage from ChatGPT, updated 13:44 IST\nPlan          plus\nCredits       none\nSpend limit   not reached\n\nLimits\n- codex (5h window): 42% used, resets 15:44 IST\n",
            local_text,
        );
    }

    const json = try contract.render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("chatgpt", root.get("source").?.string);
    try std.testing.expectEqual(@as(i64, at), root.get("fetched_at_ms").?.integer);
    const codex = root.get("codex").?.object;
    try std.testing.expectEqualStrings("plus", codex.get("plan").?.string);
    try std.testing.expectEqual(@as(i64, 18000), codex.get("limits").?.array.items[0].object.get("primary").?.object.get("window_seconds").?.integer);
}

pub const SlackSnapshot = struct {
    action: []const u8,
    installed: bool,
    app_id: ?[]const u8,
    team_id: ?[]const u8,
    bot_user_id: ?[]const u8,
    expires_at_ms: ?i64,
    refresh_expires_at_ms: ?i64,

    pub fn render(self: SlackSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (format == .json) {
            try text_utils.writeJsonCompact(self, &out.writer);
        } else if (!self.installed) {
            try out.writer.writeAll("No local Slack bot installation. Run fx slack install.\n");
        } else {
            try out.writer.writeAll(if (std.mem.eql(u8, self.action, "install"))
                "fx is now installed in your Slack workspace.\n"
            else
                "Your fx Slack bot credentials are saved on this computer.\n");
            if (self.expires_at_ms) |expiry| {
                if (local_time.local(expiry)) |reading| {
                    var date_buf: [24]u8 = undefined;
                    try out.writer.print("Access expires on {s} at ", .{formatDate(&date_buf, &reading)});
                    try writeClock(&out.writer, &reading);
                    try out.writer.writeAll(".\n");
                } else {
                    try out.writer.writeAll("Access expiration time is unavailable.\n");
                }
                try out.writer.writeAll("Run fx slack refresh to renew locally.\n");
            }
        }
        return out.toOwnedSlice();
    }
};

test "hook list renders text and JSON from one snapshot" {
    const alloc = std.testing.allocator;
    const hooks = [_]HookRow{
        .{ .id = "lint", .event = "PreToolUse", .matcher = "Bash", .command = "./check.sh", .layer = "profile", .file = "/home/visitor/.fx/hooks.json", .status = .trusted },
        .{ .id = "notes", .event = "Stop", .matcher = null, .command = "./notes.sh", .layer = "project", .file = "/work/app/.fx/hooks.json", .status = .waiting },
    };
    const problems = [_]HookProblem{.{ .file = "/work/app/.fx/hooks.json", .where = "hooks.Nope", .message = "unknown event Nope" }};
    const snapshot: HookListSnapshot = .{ .enabled = false, .workspace = "/work/app", .trust_refused = false, .hooks = &hooks, .problems = &problems };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        \\Hooks for /work/app (experimental.hooks is off: no hook runs)
        \\ID     EVENT       MATCHER  STATUS           FILE
        \\lint   PreToolUse  Bash     runs             /home/visitor/.fx/hooks.json
        \\notes  Stop        -        waits for trust  /work/app/.fx/hooks.json
        \\
        \\2 hooks: 1 running, 1 waiting for trust. Run fx hook trust to trust them.
        \\
        \\Problems:
        \\  /work/app/.fx/hooks.json (hooks.Nope): unknown event Nope
        \\
    , text);

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_list\",\"enabled\":false,\"workspace\":\"/work/app\",\"trust_refused\":false,\"hooks\":[" ++
            "{\"id\":\"lint\",\"event\":\"PreToolUse\",\"matcher\":\"Bash\",\"command\":\"./check.sh\",\"layer\":\"profile\",\"file\":\"/home/visitor/.fx/hooks.json\",\"status\":\"trusted\"}," ++
            "{\"id\":\"notes\",\"event\":\"Stop\",\"matcher\":null,\"command\":\"./notes.sh\",\"layer\":\"project\",\"file\":\"/work/app/.fx/hooks.json\",\"status\":\"waiting\"}" ++
            "],\"problems\":[{\"file\":\"/work/app/.fx/hooks.json\",\"where\":\"hooks.Nope\",\"message\":\"unknown event Nope\"}]}",
        json,
    );
}

test "hook show renders text and JSON, with the timeout in exact seconds" {
    const alloc = std.testing.allocator;
    const row: HookRow = .{ .id = "lint", .event = "PreToolUse", .matcher = "Bash", .command = "./check.sh", .layer = "profile", .file = "/home/visitor/.fx/hooks.json", .status = .trusted };
    const snapshot: HookShowSnapshot = .{ .hook = row, .timeout_ms = 60_000, .on_failure = "proceed" };

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_show\",\"hook\":{\"id\":\"lint\",\"event\":\"PreToolUse\",\"matcher\":\"Bash\",\"command\":\"./check.sh\",\"layer\":\"profile\",\"file\":\"/home/visitor/.fx/hooks.json\",\"status\":\"trusted\",\"type\":\"command\",\"timeout_seconds\":60,\"on_failure\":\"proceed\",\"named_files\":[],\"named_files_dropped\":0}}",
        json,
    );

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "matcher: Bash\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "timeout_seconds: 60\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "status: runs\n") != null);

    const fractional: HookShowSnapshot = .{ .hook = row, .timeout_ms = 1_500, .on_failure = "block" };
    const half = try fractional.render(alloc, .json);
    defer alloc.free(half);
    try std.testing.expect(std.mem.find(u8, half, "\"timeout_seconds\":1.5,") != null);
    try std.testing.expect(std.mem.find(u8, half, "\"named_files\":[]") != null);
}

test "hook list with no hooks names the files it reads and a refused trust file" {
    const alloc = std.testing.allocator;
    const files = [_][]const u8{ "/home/visitor/.fx/hooks.json", "/work/app/.fx/hooks.json" };
    const snapshot: HookListSnapshot = .{ .enabled = true, .workspace = "/work/app", .trust_refused = false, .checked_files = &files };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Hooks for /work/app\nNo hooks for this workspace.\nfx reads hook files from:\n  /home/visitor/.fx/hooks.json\n  /work/app/.fx/hooks.json\n",
        text,
    );

    const refused: HookListSnapshot = .{ .enabled = true, .workspace = "/work/app", .trust_refused = true, .checked_files = &files };
    const refused_text = try refused.render(alloc, .text);
    defer alloc.free(refused_text);
    try std.testing.expect(std.mem.find(u8, refused_text, "The trust file was refused, so no hook runs. See the problems below.\n") != null);
    const refused_json = try refused.render(alloc, .json);
    defer alloc.free(refused_json);
    try std.testing.expect(std.mem.find(u8, refused_json, "\"trust_refused\":true,\"hooks\":[]") != null);
}

test "hook trust, untrust, and state render text and JSON" {
    const alloc = std.testing.allocator;
    const file = "/home/visitor/.fx/hooks-trust.json";
    const listed_hooks = [_]folder_trust.ListedHook{.{ .id = "lint", .event = "PreToolUse", .matcher = "shell", .command = "./check.sh" }};
    const listed = [_]folder_trust.ListedFile{.{
        .hook_file = .{ .path = "/work/app/.fx/hooks.json", .file_index = 0, .file_layer = .project, .layer = .project, .hooks_sha256 = @splat(0), .state = .waits_for_trust },
        .shown = ".fx/hooks.json",
        .hooks = &listed_hooks,
    }};

    const one: HookTrustSnapshot = .{ .trusted = &.{"lint"}, .file = file, .folder = "/work/app", .files = &listed, .mcp = false, .saved = true };
    const one_text = try one.render(alloc, .text);
    defer alloc.free(one_text);
    try std.testing.expectEqualStrings(
        "Trusted this folder: /work/app\n  .fx/hooks.json\n    lint  PreToolUse shell: ./check.sh\nSaved to /home/visitor/.fx/hooks-trust.json.\n",
        one_text,
    );
    const one_no_list: HookTrustSnapshot = .{ .trusted = &.{"lint"}, .file = file, .folder = "/work/app", .files = &listed, .mcp = false, .saved = true, .include_listing = false };
    const one_no_list_text = try one_no_list.render(alloc, .text);
    defer alloc.free(one_no_list_text);
    try std.testing.expectEqualStrings(
        "Trusted this folder: /work/app\nSaved to /home/visitor/.fx/hooks-trust.json.\n",
        one_no_list_text,
    );
    const unsaved: HookTrustSnapshot = .{ .trusted = &.{"lint"}, .file = file, .folder = "/work/app", .files = &listed, .mcp = false, .saved = false };
    const unsaved_text = try unsaved.render(alloc, .text);
    defer alloc.free(unsaved_text);
    try std.testing.expectEqualStrings("No changes saved for this folder: /work/app.\n", unsaved_text);
    const one_json = try one.render(alloc, .json);
    defer alloc.free(one_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_trust\",\"trusted\":[\"lint\"],\"file\":\"/home/visitor/.fx/hooks-trust.json\",\"folder\":\"/work/app\",\"files\":[{\"path\":\"/work/app/.fx/hooks.json\",\"hooks\":[{\"id\":\"lint\",\"event\":\"PreToolUse\",\"matcher\":\"shell\",\"command\":\"./check.sh\"}]}],\"mcp\":false,\"saved\":true}",
        one_json,
    );

    const none: HookTrustSnapshot = .{ .trusted = &.{}, .file = file, .folder = "/work/app", .saved = false };
    const none_text = try none.render(alloc, .text);
    defer alloc.free(none_text);
    try std.testing.expectEqualStrings("No hooks in this folder wait for trust: /work/app\n", none_text);
    const none_saved: HookTrustSnapshot = .{ .trusted = &.{}, .file = file, .folder = "/work/app", .saved = true };
    const none_saved_text = try none_saved.render(alloc, .text);
    defer alloc.free(none_saved_text);
    try std.testing.expectEqualStrings("No hooks in this folder wait for trust: /work/app\nSaved to /home/visitor/.fx/hooks-trust.json.\n", none_saved_text);

    const removed: HookUntrustSnapshot = .{ .folder = "/work/app", .removed = true, .file = file };
    const removed_text = try removed.render(alloc, .text);
    defer alloc.free(removed_text);
    try std.testing.expectEqualStrings("Removed the trust of this folder: /work/app. Its hooks wait for trust again. Saved to /home/visitor/.fx/hooks-trust.json.\n", removed_text);
    const kept: HookUntrustSnapshot = .{ .folder = "/work/app", .removed = false, .file = file };
    const kept_json = try kept.render(alloc, .json);
    defer alloc.free(kept_json);
    try std.testing.expectEqualStrings("{\"kind\":\"hook_untrust\",\"folder\":\"/work/app\",\"removed\":false,\"mcp\":false,\"file\":\"/home/visitor/.fx/hooks-trust.json\"}", kept_json);
    const hooks_only: HookUntrustSnapshot = .{ .folder = "/work/app", .removed = true, .mcp = false, .file = file };
    const hooks_only_text = try hooks_only.render(alloc, .text);
    defer alloc.free(hooks_only_text);
    try std.testing.expectEqualStrings(
        "Removed the trust of this folder: /work/app. Its hooks wait for trust again. Saved to /home/visitor/.fx/hooks-trust.json.\n",
        hooks_only_text,
    );

    const off: HookStateSnapshot = .{ .id = "lint", .disabled = true, .file = file };
    const off_text = try off.render(alloc, .text);
    defer alloc.free(off_text);
    try std.testing.expectEqualStrings("Disabled hook lint for this workspace. Saved to /home/visitor/.fx/hooks-trust.json.\n", off_text);
    const off_json = try off.render(alloc, .json);
    defer alloc.free(off_json);
    try std.testing.expectEqualStrings("{\"kind\":\"hook_state\",\"id\":\"lint\",\"disabled\":true,\"file\":\"/home/visitor/.fx/hooks-trust.json\"}", off_json);
}

test "a refused trust change renders its failure as JSON" {
    const alloc = std.testing.allocator;
    const failure: CommandFailureSnapshot = .{
        .kind = "hook_trust",
        .message = "The trust file was refused: other users can write this file; fx runs no hook until you run chmod go-w on it",
        .code = "TrustFileRefused",
    };
    const json = try failure.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_trust\",\"error\":\"The trust file was refused: other users can write this file; fx runs no hook until you run chmod go-w on it\",\"code\":\"TrustFileRefused\"}",
        json,
    );
}

test "hook show keeps its named-file fields, always empty" {
    const alloc = std.testing.allocator;
    const row: HookRow = .{ .id = "lint", .event = "PreToolUse", .matcher = null, .command = "./check.sh", .layer = "project", .file = "/work/app/.fx/hooks.json", .status = .waiting };
    const snapshot: HookShowSnapshot = .{ .hook = row, .timeout_ms = 500, .on_failure = "proceed" };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "timeout_seconds: 0.5\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "status: waits for trust\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "named_files") == null);

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"named_files\":[],\"named_files_dropped\":0}}") != null);
}

test "the list hint is left out when the trust file is refused" {
    const alloc = std.testing.allocator;
    const hooks = [_]HookRow{
        .{ .id = "lint", .event = "PreToolUse", .matcher = null, .command = "./check.sh", .layer = "project", .file = "/work/app/.fx/hooks.json", .status = .waiting },
    };
    const snapshot: HookListSnapshot = .{ .enabled = true, .workspace = "/work/app", .trust_refused = true, .hooks = &hooks };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Run fx hook trust") == null);
    try std.testing.expect(std.mem.find(u8, text, "1 waiting for trust.\n") != null);
}

test "hook test renders a deny with its notice as text and JSON" {
    const alloc = std.testing.allocator;
    const notices = [_]HookNoticeRow{.{ .kind = "message", .hook_id = "lint", .text = "no rm" }};
    const snapshot: HookTestSnapshot = .{
        .event = "PreToolUse",
        .match = "shell",
        .ran = 1,
        .trust_refused = false,
        .decision = "deny",
        .reason = "no rm",
        .decided_by = "lint",
        .notices = &notices,
    };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Ran 1 hook for PreToolUse.\ndecision: deny\nreason: no rm\ndecided_by: lint\nnotice: message from lint: no rm\n", text);

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_test\",\"event\":\"PreToolUse\",\"ran\":1,\"decision\":\"deny\",\"reason\":\"no rm\",\"decided_by\":\"lint\",\"updated_input\":null,\"additional_context\":null,\"continue_reason\":null,\"stop_reason\":null,\"updated_output\":null,\"retry\":false,\"notices\":[{\"kind\":\"message\",\"hook_id\":\"lint\",\"text\":\"no rm\"}],\"trust_refused\":false,\"trust_newer_version\":false,\"skipped_waiting\":0,\"skipped_changed\":0,\"untrusted_or_changed_ran\":[]}",
        json,
    );
}

test "hook test with no matching hook says so, and says why when trust is refused" {
    const alloc = std.testing.allocator;
    const none: HookTestSnapshot = .{ .event = "PreToolUse", .match = "read_file", .ran = 0, .trust_refused = false, .decision = "proceed" };
    const none_text = try none.render(alloc, .text);
    defer alloc.free(none_text);
    try std.testing.expectEqualStrings("No hook matched PreToolUse for \"read_file\".\n", none_text);

    const refused: HookTestSnapshot = .{ .event = "PreToolUse", .ran = 0, .trust_refused = true, .decision = "proceed" };
    const refused_text = try refused.render(alloc, .text);
    defer alloc.free(refused_text);
    try std.testing.expectEqualStrings("The trust file was refused, so no hook runs.\n", refused_text);
    const refused_json = try refused.render(alloc, .json);
    defer alloc.free(refused_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_test\",\"event\":\"PreToolUse\",\"ran\":0,\"decision\":\"proceed\",\"reason\":null,\"decided_by\":null,\"updated_input\":null,\"additional_context\":null,\"continue_reason\":null,\"stop_reason\":null,\"updated_output\":null,\"retry\":false,\"notices\":[],\"trust_refused\":true,\"trust_newer_version\":false,\"skipped_waiting\":0,\"skipped_changed\":0,\"untrusted_or_changed_ran\":[]}",
        refused_json,
    );

    const newer: HookTestSnapshot = .{ .event = "PreToolUse", .ran = 0, .trust_refused = false, .trust_newer_version = true, .decision = "proceed" };
    const newer_text = try newer.render(alloc, .text);
    defer alloc.free(newer_text);
    try std.testing.expectEqualStrings("The trust file was written by a newer version of fx and is opened read-only, so no hook runs.\n", newer_text);
    const newer_json = try newer.render(alloc, .json);
    defer alloc.free(newer_json);
    try std.testing.expect(std.mem.endsWith(u8, newer_json, ",\"trust_refused\":false,\"trust_newer_version\":true,\"skipped_waiting\":0,\"skipped_changed\":0,\"untrusted_or_changed_ran\":[]}"));
}

test "hook test says how many waiting hooks fx's own agent skipped, in text and in JSON" {
    const alloc = std.testing.allocator;
    const skipped: HookTestSnapshot = .{ .event = "PreToolUse", .match = "shell", .ran = 0, .trust_refused = false, .decision = "proceed", .skipped_waiting = 2, .skipped_changed = 1 };
    const text = try skipped.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "No hook matched PreToolUse for \"shell\".\nSkipped 2 waiting hooks: fx's own agent runs only trusted hooks.\nSkipped 1 changed hook: fx's own agent runs only trusted hooks.\n",
        text,
    );
    const json = try skipped.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expect(std.mem.endsWith(u8, json, ",\"trust_refused\":false,\"trust_newer_version\":false,\"skipped_waiting\":2,\"skipped_changed\":1,\"untrusted_or_changed_ran\":[]}"));

    const ran_untrusted: HookTestSnapshot = .{
        .event = "PreToolUse",
        .ran = 1,
        .trust_refused = false,
        .decision = "proceed",
        .untrusted_or_changed_ran = &.{"lint"},
    };
    const ran_untrusted_json = try ran_untrusted.render(alloc, .json);
    defer alloc.free(ran_untrusted_json);
    try std.testing.expect(std.mem.endsWith(u8, ran_untrusted_json, ",\"untrusted_or_changed_ran\":[\"lint\"]}"));
}

test "hook text escapes control bytes from the hook's own text in each text render, and JSON keeps them escaped" {
    const alloc = std.testing.allocator;
    const esc = "\x1b[31m";

    const row: HookRow = .{
        .id = "bad" ++ esc,
        .event = "PreToolUse",
        .matcher = "shell" ++ esc,
        .command = "true",
        .layer = "project",
        .file = "/fixture/.fx/hooks.json",
        .status = .waiting,
    };
    const list: HookListSnapshot = .{ .enabled = true, .workspace = "/fixture", .trust_refused = false, .hooks = &.{row} };
    const list_text = try list.render(alloc, .text);
    defer alloc.free(list_text);
    try std.testing.expect(std.mem.findScalar(u8, list_text, 0x1b) == null);
    try std.testing.expectEqualStrings(
        \\Hooks for /fixture
        \\ID           EVENT       MATCHER        STATUS           FILE
        \\bad\x1b[31m  PreToolUse  shell\x1b[31m  waits for trust  /fixture/.fx/hooks.json
        \\
        \\1 hook: 0 running, 1 waiting for trust. Run fx hook trust to trust them.
        \\
    , list_text);

    const test_result: HookTestSnapshot = .{
        .event = "PreToolUse",
        .match = "shell" ++ esc,
        .ran = 1,
        .trust_refused = false,
        .decision = "deny",
        .reason = "no" ++ esc,
        .decided_by = "guard",
        .notices = &.{.{ .kind = "message", .hook_id = "guard", .text = "hi" ++ esc }},
    };
    const test_text = try test_result.render(alloc, .text);
    defer alloc.free(test_text);
    try std.testing.expect(std.mem.findScalar(u8, test_text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, test_text, "reason: no") != null);
    const test_json = try test_result.render(alloc, .json);
    defer alloc.free(test_json);
    try std.testing.expect(std.mem.find(u8, test_json, "no\\u001b[31m") != null);

    const entry: HookLogEntry = .{
        .time_ms = 1700000000000,
        .event = "PreToolUse",
        .match = "shell" ++ esc,
        .surface = "ask",
        .session_id = null,
        .ran = 1,
        .decision = "deny",
        .decided_by = "guard" ++ esc,
        .reason = "no" ++ esc,
        .notices = 0,
    };
    const log: HookLogSnapshot = .{ .file = "/fixture/logs/hooks.jsonl", .entries = &.{entry} };
    const log_text = try log.render(alloc, .text);
    defer alloc.free(log_text);
    try std.testing.expect(std.mem.findScalar(u8, log_text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, log_text, "reason: no") != null);
}

test "hook log table escapes control bytes in the event and decision cells" {
    const alloc = std.testing.allocator;
    const esc = "\x1b[31m";

    const entry: HookLogEntry = .{
        .time_ms = 1700000000000,
        .event = "PreTool" ++ esc,
        .match = null,
        .surface = "ask",
        .session_id = null,
        .ran = 1,
        .decision = "deny" ++ esc,
        .decided_by = null,
        .reason = null,
        .notices = 0,
    };
    const log: HookLogSnapshot = .{ .file = "/fixture/logs/hooks.jsonl", .entries = &.{entry} };
    const text = try log.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, text, "PreTool\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, text, "deny\\x1b") != null);
}

test "hook test writes a PreToolUse input as JSON and a prompt rewrite as a string" {
    const alloc = std.testing.allocator;
    const pre: HookTestSnapshot = .{
        .event = "PreToolUse",
        .ran = 1,
        .trust_refused = false,
        .decision = "allow",
        .updated_input = "{\"command\":\"ls\"}",
        .updated_input_is_json = true,
    };
    const pre_json = try pre.render(alloc, .json);
    defer alloc.free(pre_json);
    try std.testing.expect(std.mem.find(u8, pre_json, "\"updated_input\":{\"command\":\"ls\"},") != null);
    const pre_text = try pre.render(alloc, .text);
    defer alloc.free(pre_text);
    try std.testing.expect(std.mem.find(u8, pre_text, "updated_input: {\"command\":\"ls\"}\n") != null);

    const prompt: HookTestSnapshot = .{
        .event = "UserPromptSubmit",
        .ran = 1,
        .trust_refused = false,
        .decision = "proceed",
        .updated_input = "rewritten text",
    };
    const prompt_json = try prompt.render(alloc, .json);
    defer alloc.free(prompt_json);
    try std.testing.expect(std.mem.find(u8, prompt_json, "\"updated_input\":\"rewritten text\",") != null);
}

test "hook log renders text and JSON from one snapshot" {
    const alloc = std.testing.allocator;
    local_time.test_zone = .{ .offset_s = -5 * 3600, .name = "EST" };
    defer local_time.test_zone = .utc;
    const entries = [_]HookLogEntry{
        .{ .time_ms = 1_700_000_000_000, .event = "PreToolUse", .match = "shell", .surface = "ask", .session_id = null, .ran = 1, .decision = "deny", .decided_by = "guard", .reason = "no rm", .notices = 0 },
        .{ .time_ms = 1_700_000_060_000, .event = "Stop", .match = null, .surface = "interactive", .session_id = "s1", .ran = 2, .decision = "proceed", .decided_by = null, .reason = null, .notices = 1 },
    };
    const snapshot: HookLogSnapshot = .{ .file = "/home/visitor/.fx/logs/hooks.jsonl", .entries = &entries, .skipped_lines = 1 };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "TIME                 EVENT       MATCH  RAN  DECISION  BY\n" ++
            "2023-11-14 17:13:20  PreToolUse  shell  1    deny      guard\n" ++
            "  reason: no rm\n" ++
            "2023-11-14 17:14:20  Stop        -      2    proceed   -\n" ++
            "1 line could not be read.\n",
        text,
    );

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"hook_log\",\"file\":\"/home/visitor/.fx/logs/hooks.jsonl\",\"entries\":[" ++
            "{\"time_ms\":1700000000000,\"event\":\"PreToolUse\",\"match\":\"shell\",\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"deny\",\"decided_by\":\"guard\",\"reason\":\"no rm\",\"notices\":0,\"changed\":[]}," ++
            "{\"time_ms\":1700000060000,\"event\":\"Stop\",\"match\":null,\"surface\":\"interactive\",\"session_id\":\"s1\",\"ran\":2,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"notices\":1,\"changed\":[]}" ++
            "],\"skipped_lines\":1}",
        json,
    );

    const changed_entry = [_]HookLogEntry{
        .{ .time_ms = 1_700_000_000_000, .event = "PreToolUse", .match = "shell", .surface = "ask", .session_id = null, .ran = 0, .decision = "proceed", .decided_by = null, .reason = null, .notices = 1, .changed = &.{"guard"} },
    };
    const changed_json = try (HookLogSnapshot{ .file = "/home/visitor/.fx/logs/hooks.jsonl", .entries = &changed_entry }).render(alloc, .json);
    defer alloc.free(changed_json);
    try std.testing.expect(std.mem.find(u8, changed_json, "\"changed\":[\"guard\"]") != null);
}

test "hook log with no run says so, names the log, and counts lines it could not read" {
    const alloc = std.testing.allocator;
    const empty: HookLogSnapshot = .{ .file = "/home/visitor/.fx/logs/hooks.jsonl" };
    const text = try empty.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("No hook has run yet.\nLog: /home/visitor/.fx/logs/hooks.jsonl\n", text);
    const json = try empty.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings("{\"kind\":\"hook_log\",\"file\":\"/home/visitor/.fx/logs/hooks.jsonl\",\"entries\":[],\"skipped_lines\":0}", json);

    const broken: HookLogSnapshot = .{ .file = "/home/visitor/.fx/logs/hooks.jsonl", .skipped_lines = 2 };
    const broken_text = try broken.render(alloc, .text);
    defer alloc.free(broken_text);
    try std.testing.expectEqualStrings("No hook has run yet.\nLog: /home/visitor/.fx/logs/hooks.jsonl\n2 lines could not be read.\n", broken_text);
}

test "slack text reads the access expiry in the local zone" {
    const alloc = std.testing.allocator;
    var snapshot: SlackSnapshot = .{
        .action = "status",
        .installed = true,
        .app_id = null,
        .team_id = null,
        .bot_user_id = null,
        // 2026-10-15 00:00 UTC.
        .expires_at_ms = 20741 * std.time.ms_per_day,
        .refresh_expires_at_ms = null,
    };
    const utc_text = try snapshot.render(alloc, .text);
    defer alloc.free(utc_text);
    try std.testing.expect(std.mem.find(u8, utc_text, "Access expires on Oct 15, 2026 at 00:00 UTC.\n") != null);

    local_time.test_zone = .{ .offset_s = -7 * std.time.s_per_hour, .name = "PDT" };
    defer local_time.test_zone = .utc;
    const local_text = try snapshot.render(alloc, .text);
    defer alloc.free(local_text);
    try std.testing.expect(std.mem.find(u8, local_text, "Access expires on Oct 14, 2026 at 17:00 PDT.\n") != null);

    snapshot.expires_at_ms = -1;
    const unknown_text = try snapshot.render(alloc, .text);
    defer alloc.free(unknown_text);
    try std.testing.expect(std.mem.find(u8, unknown_text, "Access expiration time is unavailable.\n") != null);
}

pub const plain_build_label_bytes: usize = 96;
const dev_revision_bytes: usize = 7;

pub fn writePlainBuildLabel(
    out: []u8,
    channel: update_target.Channel,
    version_text: []const u8,
    revision: []const u8,
) ![]const u8 {
    if (channel != .dev) return std.mem.print(out, "v{s}", .{version_text});
    if (revision.len < dev_revision_bytes or std.mem.eql(u8, revision, "unknown")) {
        return std.mem.print(out, "v{s} [dev]", .{version_text});
    }
    return std.mem.print(out, "v{s}-{s} [dev]", .{
        version_text,
        revision[0..dev_revision_bytes],
    });
}

/// Caller owns the returned slice.
pub fn oneOffHeaderMessageStyled(alloc: Allocator, color: bool) ![]u8 {
    const channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
    var label_buf: [plain_build_label_bytes]u8 = undefined;
    const build_label = try writePlainBuildLabel(
        &label_buf,
        channel,
        build_options.app_version,
        build_options.git_commit,
    );
    if (!color) return alloc.print("𝒇x {s}\n", .{build_label});
    return alloc.print("\x1b[1m𝒇x\x1b[0m {s}\n", .{build_label});
}

test "writePlainBuildLabel keeps dev builds free of embedded dim escapes" {
    var buf: [plain_build_label_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("v0.0.5", try writePlainBuildLabel(&buf, .stable, "0.0.5", "abcdef123456"));
    try std.testing.expectEqualStrings("v0.0.5-abcdef1 [dev]", try writePlainBuildLabel(&buf, .dev, "0.0.5", "abcdef123456"));
    try std.testing.expectEqualStrings("v0.0.5 [dev]", try writePlainBuildLabel(&buf, .dev, "0.0.5", "unknown"));
}

test "oneOffHeaderMessageStyled uses adaptive bold brand without help hint" {
    const alloc = std.testing.allocator;
    const channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
    var label_buf: [plain_build_label_bytes]u8 = undefined;
    const build_label = try writePlainBuildLabel(
        &label_buf,
        channel,
        build_options.app_version,
        build_options.git_commit,
    );

    const styled = try oneOffHeaderMessageStyled(alloc, true);
    defer alloc.free(styled);
    const expected_styled = try alloc.print("\x1b[1m𝒇x\x1b[0m {s}\n", .{build_label});
    defer alloc.free(expected_styled);
    try std.testing.expectEqualStrings(expected_styled, styled);
    try std.testing.expect(std.mem.find(u8, styled, "Run /help for commands") == null);

    const plain = try oneOffHeaderMessageStyled(alloc, false);
    defer alloc.free(plain);
    const expected_plain = try alloc.print("𝒇x {s}\n", .{build_label});
    defer alloc.free(expected_plain);
    try std.testing.expectEqualStrings(expected_plain, plain);
    try std.testing.expect(std.mem.findScalar(u8, plain, '\x1b') == null);
}

test "status omits Vercel AI Gateway when only Google plan or key is connected" {
    const alloc = std.testing.allocator;
    const plan_only = StatusSnapshot{
        .model = "gemini-4-hydrogen",
        .provider = .google,
        .auth = .{
            .active_source = .google_subscription,
            .gateway_connected = false,
            .google_connected = true,
        },
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const text = try plan_only.renderText(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "connected_providers=Google\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Vercel AI Gateway") == null);
    try std.testing.expectEqualStrings(
        \\[status] model=gemini-4-hydrogen
        \\[status] model_source=Google
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=Google AI Ultra plan
        \\[status] connected_providers=Google
        \\[status] auth_refreshable=true
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , text);

    const json = try plan_only.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"connected_providers\":[\"google\"]") != null);
    try std.testing.expect(std.mem.find(u8, json, "vercel-ai-gateway") == null);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"gemini-4-hydrogen\",\"model_source\":\"Google\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"Google AI Ultra plan\",\"connected_providers\":[\"google\"],\"auth_refreshable\":true,\"permission_mode\":\"auto\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        json,
    );

    const configured_and_google = StatusSnapshot{
        .model = "custom-model",
        .provider = model_provider.parse("custom").?,
        .auth = .{
            .active_source = .configured,
            .gateway_connected = false,
            .google_connected = true,
        },
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const configured_text = try configured_and_google.renderText(alloc);
    defer alloc.free(configured_text);
    try std.testing.expect(std.mem.find(u8, configured_text, "connected_providers=custom, Google\n") != null);
    try std.testing.expectEqualStrings(
        \\[status] model=custom-model
        \\[status] model_source=custom
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=configured provider
        \\[status] connected_providers=custom, Google
        \\[status] auth_refreshable=false
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , configured_text);

    const configured_json = try configured_and_google.renderJson(alloc);
    defer alloc.free(configured_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"custom-model\",\"model_source\":\"custom\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"configured provider\",\"connected_providers\":[\"custom\",\"google\"],\"auth_refreshable\":false,\"permission_mode\":\"auto\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        configured_json,
    );

    // A Gemini API key, the other Google sign-in.
    const key_only = StatusSnapshot{
        .model = "gemini-4-hydrogen",
        .provider = .google,
        .auth = .{
            .active_source = .gemini_api_key,
            .gateway_connected = false,
            .google_connected = true,
        },
        .permission_mode = .auto,
        .workspace_root = "/tmp/fx",
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = 24,
    };
    const key_text = try key_only.renderText(alloc);
    defer alloc.free(key_text);
    try std.testing.expectEqualStrings(
        \\[status] model=gemini-4-hydrogen
        \\[status] model_source=Google
        \\[status] update_channel=stable
        \\[status] build_channel=stable
        \\[status] auth=Gemini API key
        \\[status] connected_providers=Google
        \\[status] auth_refreshable=false
        \\[status] permission_mode=auto
        \\[status] workspace=/tmp/fx
        \\[status] history_turns=0
        \\[status] session_permission_grants=0
        \\[status] agent_step_limit=24
        \\[status] ultrafast_requested=false
        \\
    , key_text);

    const key_json = try key_only.renderJson(alloc);
    defer alloc.free(key_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"gemini-4-hydrogen\",\"model_source\":\"Google\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"Gemini API key\",\"connected_providers\":[\"google\"],\"auth_refreshable\":false,\"permission_mode\":\"auto\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":24,\"ultrafast_requested\":false}",
        key_json,
    );
}

test "1874_U4: failed unarrived month with no cache renders no updated timestamp in text or JSON" {
    const alloc = std.testing.allocator;
    const now: i64 = 20737 * std.time.ms_per_day + 15 * std.time.ms_per_hour + 30 * std.time.ms_per_min;
    const entry: usage.cache.Entry = .{
        .today = .{
            .day = 20737,
            .at_ms = now,
            .models = &.{.{ .model = "provider/today", .totals = .{ .request_count = 2, .total_cost = 0.5 } }},
        },
    };
    const available: usage.view.Availability = .{ .days_7 = false, .month = false };
    var views: [usage.Period.all.len]usage.View = undefined;
    var built: usize = 0;
    var views_owned = true;
    errdefer if (views_owned) for (views[0..built]) |*v| v.deinit();
    for (usage.Period.all, 0..) |period, i| {
        views[i] = try usage.view.buildParts(alloc, entry, period, now, available);
        built += 1;
    }
    var snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .{ .failed = .server },
        .label = "",
        .now_ms = now,
    };
    views_owned = false;
    defer snapshot.deinit();

    const contract: UsageSnapshot = .{ .snapshot = &snapshot, .period = .month };
    const text = try contract.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Usage (month, UTC) from AI Gateway\nRefresh failed:"));
    try std.testing.expect(std.mem.find(u8, text, ", updated ") == null);
    try std.testing.expect(std.mem.find(u8, text, "Spend         $0.0000\n") != null);

    const json = try contract.render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("month", root.get("period").?.string);
    try std.testing.expectEqualStrings("failed", root.get("status").?.string);
    try std.testing.expect(root.get("fetched_at_ms").? == .null);
    try std.testing.expectEqual(@as(usize, 0), root.get("models").?.array.items.len);
}

test "ModListSnapshot, ModShowSnapshot, and ModInstallPreviewSnapshot render terminal-safe text and json" {
    const alloc = std.testing.allocator;
    const empty_text = try (ModListSnapshot{ .mods = &.{} }).render(alloc, .text);
    defer alloc.free(empty_text);
    try std.testing.expectEqualStrings("No mods installed. Add one with: fx mod add <folder|url>\n", empty_text);

    const entries = [_]ModEntrySnapshot{.{
        .name = "glm",
        .version = "1.0.0",
        .status = "on",
        .on = true,
        .source = "https://example.com/glm",
        .commit = "0123456789abcdef0123456789abcdef01234567",
        .path = "/tmp/.fx/mods/glm",
    }};
    const list_json = try (ModListSnapshot{ .mods = &entries }).render(alloc, .json);
    defer alloc.free(list_json);
    try std.testing.expect(std.mem.find(u8, list_json, "\"kind\":\"mod_list\"") != null);
    try std.testing.expect(std.mem.find(u8, list_json, "\"count\":1") != null);
    try std.testing.expect(std.mem.find(u8, list_json, "\"status\":\"on\"") != null);

    const cmd = [_][]const u8{ "/tmp/.fx/mods/glm/bin/auth\x1b[31m", "--ok" };
    const sends = [_]ModProviderSend{.{ .env = "GLM_TEAM", .header = "X-Team" }};
    const providers = [_]ModProviderView{.{
        .name = "glm",
        .protocol = "openai-chat-completions",
        .base_url = "https://example.com/v1",
        .command = &cmd,
        .sends = &sends,
    }};
    const preview = try (ModInstallPreviewSnapshot{
        .name = "glm",
        .version = "1.0.0",
        .description = "Coding plan",
        .source = "/tmp/glm",
        .providers = &providers,
    }).renderText(alloc);
    defer alloc.free(preview);
    try std.testing.expect(std.mem.findScalar(u8, preview, '\x1b') == null);
    try std.testing.expect(std.mem.find(u8, preview, "Coding plan") != null);
    try std.testing.expect(std.mem.find(u8, preview, "runs /tmp/.fx/mods/glm/bin/auth\\x1b[31m --ok") != null);
    try std.testing.expect(std.mem.find(u8, preview, "sends $GLM_TEAM in header X-Team\n") != null);

    const show_json = try (ModShowSnapshot{
        .name = "glm",
        .version = "1.0.0",
        .status = "on",
        .on = true,
        .description = "Coding plan",
        .source = "/tmp/glm",
        .path = "/tmp/.fx/mods/glm",
        .providers = &providers,
        .assets = .{
            .skills = &.{"review"},
            .profiles = &.{.{ .name = "helper", .permission_mode_ignored = true }},
            .themes = &.{"nord"},
        },
    }).render(alloc, .json);
    defer alloc.free(show_json);
    try std.testing.expect(std.mem.find(u8, show_json, "\"kind\":\"mod_show\"") != null);
    try std.testing.expect(std.mem.find(u8, show_json, "\"providers\":[{") != null);
    try std.testing.expect(std.mem.find(u8, show_json, "\"sends\":[{\"env\":\"GLM_TEAM\",\"header\":\"X-Team\"}]") != null);
    try std.testing.expect(std.mem.find(u8, show_json, "\"skills\":[\"review\"]") != null);
    try std.testing.expect(std.mem.find(u8, show_json, "\"profiles\":[{\"name\":\"helper\",\"permission_mode_ignored\":true}]") != null);
    try std.testing.expect(std.mem.find(u8, show_json, "\"themes\":[\"nord\"]") != null);

    var many_skills: [max_mod_preview_assets + 2][]const u8 = undefined;
    for (&many_skills) |*slot| slot.* = "skill";
    const bounded_preview = try (ModInstallPreviewSnapshot{
        .name = "glm",
        .version = "1.0.0",
        .source = "/tmp/glm",
        .assets = .{
            .skills = &many_skills,
            .profiles = &.{.{ .name = "helper", .permission_mode_ignored = true }},
            .themes = &.{"nord"},
        },
    }).renderText(alloc);
    defer alloc.free(bounded_preview);
    try std.testing.expect(std.mem.find(u8, bounded_preview, "skills       34\n") != null);
    try std.testing.expect(std.mem.find(u8, bounded_preview, "and 2 more\n") != null);
    try std.testing.expect(std.mem.find(u8, bounded_preview, "helper  (fx ignores its permission_mode)\n") != null);
    try std.testing.expect(std.mem.find(u8, bounded_preview, "themes       1\n") != null);
}

test "a mod description of only spaces gets no description row in show or the install preview" {
    const alloc = std.testing.allocator;
    const preview = try (ModInstallPreviewSnapshot{ .name = "glm", .version = "1.0.0", .description = "   ", .source = "/tmp/glm" }).renderText(alloc);
    defer alloc.free(preview);
    try std.testing.expect(std.mem.find(u8, preview, "Mod: glm (1.0.0)\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "description") == null);
    try std.testing.expectEqualStrings("Mod: glm (1.0.0)\n  source       /tmp/glm\n", preview);
    const show = try (ModShowSnapshot{ .name = "glm", .status = "on", .on = true, .description = "   ", .path = "/tmp/.fx/mods/glm" }).render(alloc, .text);
    defer alloc.free(show);
    try std.testing.expect(std.mem.find(u8, show, "glm\n  status       on\n") != null);
    try std.testing.expect(std.mem.find(u8, show, "description") == null);
    try std.testing.expectEqualStrings("glm\n  status       on\n  path         /tmp/.fx/mods/glm\n", show);
    // A description with words keeps its row, in the install preview and in show.
    const worded_preview = try (ModInstallPreviewSnapshot{ .name = "glm", .version = "1.0.0", .description = " Coding plan", .source = "/tmp/glm" }).renderText(alloc);
    defer alloc.free(worded_preview);
    try std.testing.expect(std.mem.find(u8, worded_preview, "  description  Coding plan\n") != null);
    const worded = try (ModShowSnapshot{ .name = "glm", .status = "on", .on = true, .description = " Coding plan", .path = "/tmp/.fx/mods/glm" }).render(alloc, .text);
    defer alloc.free(worded);
    try std.testing.expect(std.mem.find(u8, worded, "  description  Coding plan\n") != null);
}

test "ModAssetsView counts the entries past the listed ones in text and json" {
    const alloc = std.testing.allocator;
    var many_skills: [max_mod_preview_assets + 2][]const u8 = undefined;
    for (&many_skills) |*slot| slot.* = "skill";
    const preview = try (ModInstallPreviewSnapshot{
        .name = "glm",
        .version = "1.0.0",
        .source = "/tmp/glm",
        .assets = .{ .skills = &many_skills, .skills_more = 3 },
    }).renderText(alloc);
    defer alloc.free(preview);
    try std.testing.expect(std.mem.find(u8, preview, "  skills       37\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "    and 5 more\n") != null);

    const json = try (ModShowSnapshot{
        .name = "glm",
        .status = "on",
        .on = true,
        .assets = .{ .skills = &many_skills, .skills_more = 3, .profiles_more = 0, .themes_more = 2 },
    }).render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"skills_more_count\":3") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"profiles_more_count\":0") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"themes_more_count\":2") != null);
}

test "ModAssetsView lists mod MCP servers after the other assets, in text and json" {
    const alloc = std.testing.allocator;
    const no_servers_text = try (ModInstallPreviewSnapshot{ .name = "glm", .version = "1.0.0", .source = "/tmp/glm" }).renderText(alloc);
    defer alloc.free(no_servers_text);
    try std.testing.expect(std.mem.find(u8, no_servers_text, "mcp") == null);
    try std.testing.expectEqualStrings("Mod: glm (1.0.0)\n  source       /tmp/glm\n", no_servers_text);

    const args = [_][]const u8{"--stdio"};
    const variables = [_][]const u8{"GLM_TOKEN"};
    const headers = [_]ModMcpHeader{ .{ .name = "X-Static" }, .{ .name = "X-Team", .env = "GLM_TEAM" } };
    const servers = [_]ModMcpView{
        .{ .name = "glm-tools", .transport = "stdio", .command = "bin/glm\x1b[31m", .args = &args, .variables = &variables },
        .{ .name = "remote", .transport = "http", .url = "https://mcp.example.com/mcp", .headers = &headers },
    };
    const preview = try (ModInstallPreviewSnapshot{
        .name = "glm",
        .version = "1.0.0",
        .source = "/tmp/glm",
        .assets = .{ .skills = &.{"review"}, .mcp = &servers },
    }).renderText(alloc);
    defer alloc.free(preview);
    try std.testing.expect(std.mem.findScalar(u8, preview, '\x1b') == null);
    try std.testing.expect(std.mem.find(u8, preview, "  mcp          2\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "    glm-tools  stdio  bin/glm\\x1b[31m --stdio\n      uses $GLM_TOKEN\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "    remote  http  https://mcp.example.com/mcp\n      header X-Static\n      header X-Team from $GLM_TEAM\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "  skills       1\n") != null);
    try std.testing.expect(std.mem.find(u8, preview, "review\n  mcp") != null);

    const remote_only = [_]ModMcpView{servers[1]};
    const show_json = try (ModShowSnapshot{
        .name = "glm",
        .status = "on",
        .on = true,
        .assets = .{ .mcp = &remote_only },
    }).render(alloc, .json);
    defer alloc.free(show_json);
    try std.testing.expect(std.mem.find(u8, show_json, "\"mcp\":[{\"name\":\"remote\",\"transport\":\"http\",\"command\":null,\"args\":[],\"url\":\"https://mcp.example.com/mcp\",\"variables\":[],\"headers\":[{\"name\":\"X-Static\",\"env\":null},{\"name\":\"X-Team\",\"env\":\"GLM_TEAM\"}]}]") != null);
}

test "golden byte-exact text and JSON for output_contracts snapshots" {
    const alloc = std.testing.allocator;
    const expect = struct {
        fn pair(snap: anytype, want_text: []const u8, want_json: []const u8) !void {
            const got_text = try snap.render(alloc, .text);
            defer alloc.free(got_text);
            try std.testing.expectEqualStrings(want_text, got_text);
            const got_json = try snap.render(alloc, .json);
            defer alloc.free(got_json);
            try std.testing.expectEqualStrings(want_json, got_json);
        }
    };

    // 1. HookShowSnapshot
    const hook_row: HookRow = .{
        .id = "h1",
        .event = "pre_tool_use",
        .matcher = "shell",
        .command = "echo ok",
        .layer = "project",
        .file = "/Users/example/w/.fx/hooks.json",
        .status = .trusted,
    };
    try expect.pair(
        HookShowSnapshot{ .hook = hook_row, .timeout_ms = 5_000, .on_failure = "warn" },
        "id: h1\nevent: pre_tool_use\nmatcher: shell\ncommand: echo ok\nlayer: project\nfile: /Users/example/w/.fx/hooks.json\nstatus: runs\ntype: command\ntimeout_seconds: 5\non_failure: warn\n",
        "{\"kind\":\"hook_show\",\"hook\":{\"id\":\"h1\",\"event\":\"pre_tool_use\",\"matcher\":\"shell\",\"command\":\"echo ok\",\"layer\":\"project\",\"file\":\"/Users/example/w/.fx/hooks.json\",\"status\":\"trusted\",\"type\":\"command\",\"timeout_seconds\":5,\"on_failure\":\"warn\",\"named_files\":[],\"named_files_dropped\":0}}",
    );

    // 2. HookListSnapshot
    const hook_rows = [_]HookRow{hook_row};
    const hook_probs = [_]HookProblem{.{ .file = "/Users/example/w/.fx/hooks.json", .where = "line 2", .message = "bad json" }};
    try expect.pair(
        HookListSnapshot{
            .enabled = true,
            .workspace = "/Users/example/w",
            .trust_refused = false,
            .hooks = &hook_rows,
            .problems = &hook_probs,
        },
        "Hooks for /Users/example/w\nID  EVENT         MATCHER  STATUS  FILE\nh1  pre_tool_use  shell    runs    /Users/example/w/.fx/hooks.json\n\n1 hook: 1 running, 0 waiting for trust.\n\nProblems:\n  /Users/example/w/.fx/hooks.json (line 2): bad json\n",
        "{\"kind\":\"hook_list\",\"enabled\":true,\"workspace\":\"/Users/example/w\",\"trust_refused\":false,\"hooks\":[{\"id\":\"h1\",\"event\":\"pre_tool_use\",\"matcher\":\"shell\",\"command\":\"echo ok\",\"layer\":\"project\",\"file\":\"/Users/example/w/.fx/hooks.json\",\"status\":\"trusted\"}],\"problems\":[{\"file\":\"/Users/example/w/.fx/hooks.json\",\"where\":\"line 2\",\"message\":\"bad json\"}]}",
    );

    // 3. HookTestSnapshot
    const notices = [_]HookNoticeRow{.{ .kind = "warn", .hook_id = "h1", .text = "heads up" }};
    try expect.pair(
        HookTestSnapshot{
            .event = "pre_tool_use",
            .ran = 1,
            .decision = "allow",
            .reason = "clean",
            .decided_by = "h1",
            .updated_input = "{\"x\":1}",
            .updated_input_is_json = true,
            .retry = true,
            .notices = &notices,
            .trust_refused = false,
            .skipped_waiting = 1,
        },
        "Ran 1 hook for pre_tool_use.\nSkipped 1 waiting hook: fx's own agent runs only trusted hooks.\ndecision: allow\nreason: clean\ndecided_by: h1\nupdated_input: {\"x\":1}\nretry: true\nnotice: warn from h1: heads up\n",
        "{\"kind\":\"hook_test\",\"event\":\"pre_tool_use\",\"ran\":1,\"decision\":\"allow\",\"reason\":\"clean\",\"decided_by\":\"h1\",\"updated_input\":{\"x\":1},\"additional_context\":null,\"continue_reason\":null,\"stop_reason\":null,\"updated_output\":null,\"retry\":true,\"notices\":[{\"kind\":\"warn\",\"hook_id\":\"h1\",\"text\":\"heads up\"}],\"trust_refused\":false,\"trust_newer_version\":false,\"skipped_waiting\":1,\"skipped_changed\":0,\"untrusted_or_changed_ran\":[]}",
    );

    // 4. HookUntrustSnapshot + HookStateSnapshot
    try expect.pair(
        HookUntrustSnapshot{ .folder = "/Users/example/w", .removed = true, .mcp = false, .file = "/Users/example/.fx/trust.json" },
        "Removed the trust of this folder: /Users/example/w. Its hooks wait for trust again. Saved to /Users/example/.fx/trust.json.\n",
        "{\"kind\":\"hook_untrust\",\"folder\":\"/Users/example/w\",\"removed\":true,\"mcp\":false,\"file\":\"/Users/example/.fx/trust.json\"}",
    );
    try expect.pair(
        HookStateSnapshot{ .id = "h1", .disabled = true, .file = "/Users/example/.fx/trust.json" },
        "Disabled hook h1 for this workspace. Saved to /Users/example/.fx/trust.json.\n",
        "{\"kind\":\"hook_state\",\"id\":\"h1\",\"disabled\":true,\"file\":\"/Users/example/.fx/trust.json\"}",
    );

    // 5. CommandFailureSnapshot
    const fail_json = try (CommandFailureSnapshot{ .kind = "status", .code = "bad_arg", .message = "missing value" }).renderJson(alloc);
    defer alloc.free(fail_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"error\":\"missing value\",\"code\":\"bad_arg\"}",
        fail_json,
    );

    // 6. WorkspaceSnapshot (text + interactive + json)
    const add_dirs = [_]workspace_access.Entry{.{
        .path = @constCast("/Users/example/extra"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const ws_snap: WorkspaceSnapshot = .{
        .primary_directory = "/Users/example/w",
        .saved_suppressed = false,
        .additional_directories = &add_dirs,
        .mutation = .{
            .action = "add",
            .path = "/Users/example/extra",
            .saved_changed = true,
            .runtime_changed = true,
            .launch_flag_can_restore = true,
        },
    };
    try expect.pair(
        ws_snap,
        "[workspace] primary=/Users/example/w\n[workspace] saved_suppressed=false limit=16\n[workspace] add /Users/example/extra saved_changed=true runtime_changed=true launch_flag_can_restore=true\n[workspace] warning: repeating --add-dir can restore removed access on the next launch\n[workspace] additional directories:\n - /Users/example/extra saved=true command_line=false available=true active=true\n",
        "{\"kind\":\"workspace\",\"action\":\"add\",\"changed\":true,\"primary_directory\":\"/Users/example/w\",\"saved_suppressed\":false,\"limit\":16,\"path\":\"/Users/example/extra\",\"saved_changed\":true,\"runtime_changed\":true,\"launch_flag_can_restore\":true,\"additional_directories\":[{\"path\":\"/Users/example/extra\",\"saved\":true,\"command_line\":false,\"available\":true,\"active\":true}]}",
    );
    const ws_inter = try ws_snap.renderInteractiveBody(alloc);
    defer alloc.free(ws_inter);
    try std.testing.expectEqualStrings(
        "primary=/Users/example/w\nsaved_suppressed=false limit=16\nadd /Users/example/extra saved_changed=true runtime_changed=true launch_flag_can_restore=true\nwarning: repeating --add-dir can restore removed access on the next launch\nadditional directories:\n - /Users/example/extra saved=true command_line=false available=true active=true",
        ws_inter,
    );

    // 7. ConfigChangeSnapshot
    try expect.pair(
        ConfigChangeSnapshot{ .unset = false, .key = "model", .value = .{ .string = "openai/gpt-5" }, .changed = true },
        "model set to openai/gpt-5 in ~/.fx/settings.json.\n",
        "{\"kind\":\"config\",\"action\":\"set\",\"key\":\"model\",\"value\":\"openai/gpt-5\",\"changed\":true,\"file\":\"~/.fx/settings.json\"}",
    );

    // 8. ModListSnapshot + ModShowSnapshot + ModInstallPreviewSnapshot
    const mods = [_]ModEntrySnapshot{.{
        .name = "demo",
        .version = "1.2.3",
        .status = "on",
        .on = true,
        .source = "/tmp/demo",
        .pinned = true,
        .path = "/tmp/demo",
    }};
    try expect.pair(
        ModListSnapshot{ .mods = &mods, .over_limit = false },
        "NAME  VERSION  STATUS  SOURCE\ndemo  1.2.3    on      /tmp/demo\n",
        "{\"kind\":\"mod_list\",\"count\":1,\"over_limit\":false,\"mods\":[{\"name\":\"demo\",\"version\":\"1.2.3\",\"status\":\"on\",\"on\":true,\"source\":\"/tmp/demo\",\"ref\":null,\"commit\":null,\"pinned\":true,\"path\":\"/tmp/demo\",\"error\":null}]}",
    );
    const provs = [_]ModProviderView{.{
        .name = "local",
        .protocol = "openai-responses",
        .base_url = "http://127.0.0.1:8080",
        .sends = &.{.{ .env = "MY_KEY", .header = "Authorization" }},
    }};
    try expect.pair(
        ModShowSnapshot{
            .name = "demo",
            .version = "1.2.3",
            .status = "on",
            .on = true,
            .description = "example mod",
            .source = "/tmp/demo",
            .providers = &provs,
            .assets = .{ .skills = &.{"s1"}, .themes = &.{"t1"} },
        },
        "demo\n  status       on\n  version      1.2.3\n  description  example mod\n  source       /tmp/demo\n  providers    1\n    local  openai-responses  http://127.0.0.1:8080\n      sends $MY_KEY in header Authorization\n  skills       1\n    s1\n  themes       1\n    t1\n",
        "{\"kind\":\"mod_show\",\"name\":\"demo\",\"version\":\"1.2.3\",\"status\":\"on\",\"on\":true,\"description\":\"example mod\",\"source\":\"/tmp/demo\",\"ref\":null,\"commit\":null,\"pinned\":false,\"path\":null,\"error\":null,\"providers\":[{\"name\":\"local\",\"protocol\":\"openai-responses\",\"base_url\":\"http://127.0.0.1:8080\",\"command\":null,\"sends\":[{\"env\":\"MY_KEY\",\"header\":\"Authorization\"}]}],\"skills\":[\"s1\"],\"skills_more_count\":0,\"profiles\":[],\"profiles_more_count\":0,\"themes\":[\"t1\"],\"themes_more_count\":0,\"mcp\":[]}",
    );

    // 9. PermissionsSnapshot
    const pgrants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("edit_file"),
        .target_path = @constCast("/Users/example/w/a.zig"),
        .shell_epoch = 0,
    }};
    try expect.pair(
        PermissionsSnapshot{ .workspace_root = "/Users/example/w", .mode = .auto, .grants = &pgrants },
        "[permissions] mode=auto\n[permissions] configured rules: (none)\n[permissions] session grants:\n - edit_file -> a.zig\n",
        "{\"kind\":\"permissions\",\"mode\":\"auto\",\"grant_count\":1,\"grant_scope\":\"session\",\"runtime_grants_available\":true,\"rules_scope\":\"persistent_config\",\"rules\":[],\"grants\":[{\"tool_name\":\"edit_file\",\"target_path\":\"/Users/example/w/a.zig\",\"display_target\":\"a.zig\"}]}",
    );

    // 10. StatusSnapshot + SessionSummarySnapshot
    try expect.pair(
        StatusSnapshot{
            .model = "anthropic/claude-opus-5.5",
            .model_origin = "settings",
            .update_channel = "stable",
            .build_channel = "stable",
            .build_revision = "abc1234",
            .auth = .{ .active_source = .fx_login, .team = "demo-team" },
            .permission_mode = .auto,
            .workspace_root = "/Users/example/w",
            .fx_home = "/Users/example/.fx",
            .history_turns = 2,
            .session_permission_grants = 1,
            .agent_step_limit = 50,
            .ultrafast_requested = false,
            .hooks = .{ .summary = .{ .enabled = true, .count = 2, .trusted = 1, .waiting = 1, .disabled = 0, .trust_refused = false, .problems = &.{} } },
        },
        "[status] model=anthropic/claude-opus-5.5\n[status] model_origin=settings\n[status] update_channel=stable\n[status] build_channel=stable\n[status] build_revision=abc1234\n[status] auth=fx login\n[status] auth_refreshable=true\n[status] team=demo-team\n[status] permission_mode=auto\n[status] workspace=/Users/example/w\n[status] hooks=2 (1 trusted, 1 waiting for trust)\n[status] fx_home=/Users/example/.fx\n[status] history_turns=2\n[status] session_permission_grants=1\n[status] agent_step_limit=50\n[status] ultrafast_requested=false\n",
        "{\"kind\":\"status\",\"model\":\"anthropic/claude-opus-5.5\",\"model_origin\":\"settings\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"abc1234\",\"auth\":\"fx login\",\"auth_refreshable\":true,\"team\":\"demo-team\",\"permission_mode\":\"auto\",\"workspace\":\"/Users/example/w\",\"fx_home\":\"/Users/example/.fx\",\"history_turns\":2,\"session_permission_grants\":1,\"agent_step_limit\":50,\"ultrafast_requested\":false,\"hooks\":{\"enabled\":true,\"count\":2,\"trusted\":1,\"waiting\":1,\"changed\":0,\"disabled\":0,\"problems\":0,\"trust_refused\":false}}",
    );

    try expect.pair(
        SessionSummarySnapshot{ .summary = .{
            .id = @constCast("sess-42"),
            .title = @constCast("hello"),
            .preview = @constCast("world"),
            .workspace_root = @constCast("/Users/example/w"),
            .origin_workspace_root = @constCast("/Users/example/w"),
            .display_metadata_present = true,
            .created_at_ms = 1000,
            .updated_at_ms = 2000,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .history_len = 3,
        } },
        "[session] sess-42\ncreated_at_ms: 1000\nupdated_at_ms: 2000\nlanguage: en\nhistory_len: 3\n",
        "{\"kind\":\"session_summary\",\"id\":\"sess-42\",\"title\":\"hello\",\"preview\":\"world\",\"workspace_root\":\"/Users/example/w\",\"origin_workspace_root\":\"/Users/example/w\",\"created_at_ms\":1000,\"updated_at_ms\":2000,\"history_len\":3,\"conversation_language\":\"en\"}",
    );

    const invalid_mod_json = try (ModListSnapshot{
        .mods = &.{.{ .name = "bad\xff", .status = "broken", .on = false, .err = "e\x80" }},
    }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(invalid_mod_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"mod_list\",\"count\":1,\"over_limit\":false,\"mods\":[{\"name\":[98,97,100,255],\"version\":null,\"status\":\"broken\",\"on\":false,\"source\":null,\"ref\":null,\"commit\":null,\"pinned\":false,\"path\":null,\"error\":[101,128]}]}",
        invalid_mod_json,
    );
}
