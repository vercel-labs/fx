const std = @import("std");
const build_options = @import("build_options");
const fmt_rt = @import("fmt_rt.zig");
const io_mod = @import("io.zig");
const mem_utils = @import("mem_utils.zig");
const profile_paths = @import("profile_paths.zig");
const text_utils = @import("text_utils.zig");

const Allocator = std.mem.Allocator;

/// Without it every entry point below does nothing, as in a build whose
/// environment holds no `FX_TRACE*`, and the log's formatting is not built.
const trace_compiled_in = build_options.trace_log;

/// Whether this artifact includes `/trace` (`core/app/trace_report.zig`) and
/// should keep in-memory diagnostic rings. Headless `libfx_kernel` artifacts
/// (`fx-core.wasm`, `libfx-napi`) never import `core/app/`, so gating collection
/// out here drops ~640 KiB of write-only `.bss` ring buffers from `fx-core.wasm`
/// (`RULES.md` A4, RULES P3).
pub const local_diagnostics_enabled = !build_options.libfx_kernel;

const State = struct {
    configured: bool = false,
    enabled: bool = false,
    stderr_enabled: bool = false,
    lock_dropped: u64 = 0,
    scope_filter: ?[]u8 = null,
    file_path: ?[]u8 = null,
};

const default_log_max_bytes: u64 = 2 * 1024 * 1024;
const max_trace_line_bytes: usize = 64 * 1024;

const Options = struct {
    file_path: ?[]const u8 = null,
    stderr_enabled: bool = false,
    scope_filter: ?[]const u8 = null,
};

pub const TraceContext = struct {
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    /// The chat whose work this is, which `/trace` attributes its records to
    /// (`diagnostics.openChat`); 0 when the caller names none.
    chat: u64 = 0,
    /// Which send of its request a model request is, counted as the status
    /// line counts tries (`RequestRecovery.tryNumber`); 0 for a request that
    /// is not a turn's own.
    try_number: u16 = 0,
    /// Recovery backoff step for this send (`recovery.State.backoff_step`); 0 when unset.
    backoff_step: u8 = 0,
    /// Recovery offline probe step for this send (`recovery.State.offline_step`); 0 when unset.
    offline_step: u8 = 0,
};

var state_mutex: std.Io.Mutex = .init;
var state: State = .{};
var enabled_atomic = std.atomic.Value(bool).init(false);
var next_turn_id = std.atomic.Value(u64).init(1);
var next_step_id = std.atomic.Value(u64).init(1);
var next_subagent_id = std.atomic.Value(u64).init(1);

pub fn configureFromEnv(alloc: Allocator, workspace_root: []const u8) void {
    if (comptime !trace_compiled_in) return;
    const options = loadOptionsFromEnv(alloc, workspace_root) catch return;
    defer if (options.file_path) |path| alloc.free(path);
    if (options.file_path == null and !options.stderr_enabled) return;
    // Env tracing is optional; keep running if the trace sink cannot open.
    configure(options) catch {};
}

pub fn shutdown() void {
    if (!state.configured) return;

    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.scope_filter) |filter| std.heap.c_allocator.free(filter);
    if (state.file_path) |path| std.heap.c_allocator.free(path);
    enabled_atomic.store(false, .release);
    state = .{};
}

pub fn activeLogPath() ?[]const u8 {
    if (comptime !trace_compiled_in) return null;
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);
    return state.file_path;
}

pub fn nextTurnId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) return 1;
    return next_turn_id.fetchAdd(1, .seq_cst);
}

var next_step_id_wasi: u64 = 1;

pub fn nextStepId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) {
        const id = next_step_id_wasi;
        next_step_id_wasi +%= 1;
        if (next_step_id_wasi == 0) next_step_id_wasi = 1;
        return id;
    }
    return next_step_id.fetchAdd(1, .seq_cst);
}

pub fn nextSubagentId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) return 1;
    return next_subagent_id.fetchAdd(1, .seq_cst);
}

const op_str: u8 = 0x01;
const op_u64: u8 = 0x02;
const op_i64: u8 = 0x03;
const op_hex: u8 = 0x04;
const op_bool: u8 = 0x05;
const op_scope_sep: u8 = 0x06;
const op_event_sep: u8 = 0x07;
// `scope_inline_marker` only appears at `tmpl[0]`, leaving `1..0xfe` (254) for
// table scope IDs. `op_err` only appears in the format body after the scope
// (and optional event) header, where `0x7f` is never a literal (`0x20..0x7e`)
// or a phrase code (`0x08..0x1f`, `0x80..0xff`).
const op_err: u8 = 0x7f;
const scope_inline_marker: u8 = 0xff;

const scope_blob: []const u8 =
    "session\x00auth\x00mcp\x00input\x00core\x00hooks\x00" ++
    "host\x00mailbox\x00agent\x00permission\x00gateway\x00subagent\x00" ++
    "worker\x00acp\x00workspace\x00tool\x00mcp-owner\x00convert\x00" ++
    "clipboard\x00scroll\x00recovery\x00monitor\x00theme\x00full_transcript_cache\x00" ++
    "terminal_host\x00token_pass\x00config\x00ui_activity\x00resize\x00mcp-call\x00" ++
    "upgrade\x00render\x00frame_plan\x00shell\x00images\x00keychain\x00" ++
    "cache_warming\x00catalog\x00remote run\x00pacer\x00doctor\x00context\x00" ++
    "notifications\x00full_transcript\x00profile\x00indexer\x00stream\x00skills\x00" ++
    "terminal\x00terminal_client\x00interrupt\x00toolbox\x00native_clear\x00transcript_window\x00" ++
    "terminal_store\x00frame_schedule\x00frame_commit\x00transcript\x00credits\x00" ++
    "provider\x00prompt_history\x00sse\x00gemini_api_key\x00stored_key\x00remote setup\x00" ++
    "rex_rule\x00command_auth\x00ask\x00cli_ask\x00ui_observer\x00history\x00" ++
    "command_output\x00usage\x00herdr\x00context_compaction\x00compaction\x00program_status\x00" ++
    "program_resume\x00shortcuts\x00transcript.replaceable_flip\x00paint\x00host_config\x00app\x00" ++
    "frame_diff\x00shutdown\x00frame_layout\x00managed-execution\x00proxy\x00frozen_prefix\x00" ++
    "transcript_cap\x00replace\x00rex_rename\x00record\x00command_helper\x00sandbox\x00" ++
    "net\x00process_group\x00self_exe\x00web_search\x00reconstructive\x00bootstrap\x00" ++
    "shortcut\x00approval\x00trace\x00cli\x00process_tree\x00review_record\x00" ++
    "wiring\x00process\x00network\x00tools\x00undo\x00prompt\x00" ++
    "event_loop\x00frame_owner_violation\x00question\x00transcript.block_gap\x00transcript.sgr_drop_partial_tail\x00paint.rows\x00" ++
    "transcript_retention\x00transcript.visual_epoch_reset\x00transcript.raw_class\x00transcript.stream_new_turn\x00" ++
    "draft\x00control\x00decision\x00intercom\x00input_loop\x00store\x00effort\x00talker\x00";

const scope_count: usize = 131;

const scope_offsets: [scope_count + 1]u16 = blk: {
    @setEvalBranchQuota(20_000);
    if (scope_count >= scope_inline_marker) @compileError("scope_count collides with scope_inline_marker");
    var offsets: [scope_count + 1]u16 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < scope_blob.len) {
        offsets[count] = @intCast(i);
        count += 1;
        while (i < scope_blob.len and scope_blob[i] != 0) : (i += 1) {}
        i += 1;
    }
    if (count != scope_count) @compileError("scope_blob entry count mismatch");
    offsets[count] = @intCast(scope_blob.len);
    break :blk offsets;
};

fn findScopeId(comptime scope: []const u8) ?u8 {
    if (scope.len == 0) return null;
    for (0..scope_count) |idx| {
        const start = scope_offsets[idx];
        const end = scope_offsets[idx + 1] - 1;
        if (end - start == scope.len and scope_blob[start] == scope[0]) {
            if (std.mem.eql(u8, scope_blob[start..end], scope)) return @intCast(idx + 1);
        }
    }
    return null;
}

fn lookupScope(id: u8) []const u8 {
    if (id == 0 or id > scope_count) return "";
    const idx: usize = id - 1;
    return scope_blob[scope_offsets[idx] .. scope_offsets[idx + 1] - 1];
}

fn decodeScope(tmpl: [*:0]const u8) struct { scope: []const u8, rest: [*:0]const u8 } {
    if (tmpl[0] == scope_inline_marker) {
        var i: usize = 1;
        while (tmpl[i] != 0 and tmpl[i] != op_scope_sep) : (i += 1) {}
        return .{ .scope = tmpl[1..i], .rest = if (tmpl[i] == op_scope_sep) tmpl + i + 1 else tmpl + i };
    }
    return .{ .scope = lookupScope(tmpl[0]), .rest = tmpl + 1 };
}

const phrase_blob: []const u8 =
    " re s: =\x01 =\x02 =\x01=\x02CP_reable ationablailansabacada" ++
    "galamanaparasatavbytes=\x02 bytes=\x02bytesbobycommcal" ++
    "capcomconchcodropped drod event=err=\x01evente=\x01 ed" ++
    " ed_endenter errerve e=e_ecedelemeneperesetevewe" ++
    "xfailed err=\x01failed failfilhoid=\x01 ing indingioni" ++
    "digilinisitkindk l_lelilomodmonot noourcorkourou" ++
    "tonoroupped proplpppuquestquequreason=reasonreas" ++
    "red redresrowrerosession=\x01 sessionsourcs=\x02 sions" ++
    "tarsesstos s_stted the tionturntertestooturt t_t" ++
    "htitotrtuulunupusvalworkwny y_";

const phrase_offsets: [153]u16 = .{
    0,   3,   5,   7,   10,  13,  15,  17,  19,  22,  27,  32,
    35,  38,  41,  43,  45,  47,  49,  51,  53,  55,  57,  59,
    61,  63,  65,  73,  80,  85,  87,  89,  93,  96,  99,  102,
    105, 107, 109, 117, 120, 122, 128, 133, 138, 142, 145, 148,
    151, 154, 157, 160, 163, 165, 167, 169, 171, 173, 175, 177,
    179, 181, 183, 185, 187, 189, 191, 193, 205, 212, 216, 219,
    221, 226, 230, 233, 236, 239, 241, 243, 245, 247, 249, 251,
    255, 257, 259, 261, 263, 265, 268, 270, 274, 276, 280, 283,
    286, 289, 291, 293, 295, 300, 303, 305, 307, 309, 314, 317,
    319, 326, 332, 336, 340, 343, 346, 349, 351, 353, 363, 370,
    375, 379, 383, 387, 390, 393, 395, 397, 399, 403, 407, 411,
    415, 418, 421, 424, 427, 429, 431, 433, 435, 437, 439, 441,
    443, 445, 447, 449, 452, 456, 458, 460, 462,
};

const phrase_buckets: [128][2]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var buckets: [128][2]u8 = @splat(.{ 0, 0 });
    var idx: usize = 0;
    while (idx < 152) {
        const b = phrase_blob[phrase_offsets[idx]];
        const start: u8 = @intCast(idx);
        while (idx < 152 and phrase_blob[phrase_offsets[idx]] == b) : (idx += 1) {}
        buckets[b] = .{ start, @intCast(idx) };
    }
    break :blk buckets;
};

inline fn phraseCodeForIdx(idx: usize) u8 {
    return if (idx < 24) @intCast(0x08 + idx) else @intCast(0x80 + (idx - 24));
}

inline fn phraseIdxForCode(c: u8) ?u8 {
    if (c >= 0x80) return @intCast((c - 0x80) + 24);
    if (c >= 0x08 and c <= 0x1f) return @intCast(c - 0x08);
    return null;
}

const max_packed_args: usize = 24;

const ArgKind = enum { str, enum_tag, error_name, u64_val, i64_val, bool_val };

const CompiledTemplate = struct {
    tmpl: [*:0]const u8,
    word_count: usize,
    arg_count: usize,
    kinds: [max_packed_args]ArgKind,
};

fn isSliceOrPtrToByteArray(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .pointer) return false;
    const ptr = ti.pointer;
    if (ptr.size == .slice and ptr.child == u8) return true;
    if (ptr.size == .one) {
        const ci = @typeInfo(ptr.child);
        if (ci == .array and ci.array.child == u8) return true;
    }
    return false;
}

const PackedSpec = struct {
    op: u8,
    kind: ArgKind,
    words: usize,
};

fn isPrintableAscii(comptime text: []const u8) bool {
    for (text) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

fn classifyIntArg(comptime FT: type) ?PackedSpec {
    const ti = @typeInfo(FT);
    if (ti != .int or ti.int.bits == 0 or ti.int.bits > 64) return null;
    if (ti.int.signedness == .signed) {
        return .{ .op = op_i64, .kind = .i64_val, .words = 1 };
    }
    return .{ .op = op_u64, .kind = .u64_val, .words = 1 };
}

fn classifySpec(comptime spec: []const u8, comptime FT: type) ?PackedSpec {
    if (spec.len == 0) {
        if (FT == bool) return .{ .op = op_bool, .kind = .bool_val, .words = 1 };
        return classifyIntArg(FT);
    }
    if (spec.len != 1) return null;
    return switch (spec[0]) {
        's' => if (isSliceOrPtrToByteArray(FT)) .{ .op = op_str, .kind = .str, .words = 2 } else null,
        't' => switch (@typeInfo(FT)) {
            .@"enum" => .{ .op = op_str, .kind = .enum_tag, .words = 2 },
            .@"union" => |u| if (u.tag_type != null) .{ .op = op_str, .kind = .enum_tag, .words = 2 } else null,
            .error_set => .{ .op = op_err, .kind = .error_name, .words = 1 },
            else => null,
        },
        'd' => classifyIntArg(FT),
        'x' => blk: {
            const ti = @typeInfo(FT);
            if (ti != .int or ti.int.signedness != .unsigned or ti.int.bits == 0 or ti.int.bits > 64) break :blk null;
            break :blk .{ .op = op_hex, .kind = .u64_val, .words = 1 };
        },
        else => null,
    };
}

fn ParsedFormatBody(comptime max_len: usize) type {
    return struct {
        raw: [max_len]u8,
        raw_len: usize,
        kinds: [max_packed_args]ArgKind,
        arg_count: usize,
        word_count: usize,
    };
}

fn parseFormatBody(comptime fmt: []const u8, comptime field_types: []const type) ?ParsedFormatBody(fmt.len) {
    var res: ParsedFormatBody(fmt.len) = .{
        .raw = undefined,
        .raw_len = 0,
        .kinds = undefined,
        .arg_count = 0,
        .word_count = 0,
    };
    var i: usize = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        if (c == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                res.raw[res.raw_len] = '{';
                res.raw_len += 1;
                i += 2;
                continue;
            }
            const close = std.mem.findScalarPos(u8, fmt, i + 1, '}') orelse return null;
            if (res.arg_count >= field_types.len) return null;
            const packed_spec = classifySpec(fmt[i + 1 .. close], field_types[res.arg_count]) orelse return null;
            res.raw[res.raw_len] = packed_spec.op;
            res.raw_len += 1;
            res.kinds[res.arg_count] = packed_spec.kind;
            res.word_count += packed_spec.words;
            res.arg_count += 1;
            i = close + 1;
            continue;
        }
        if (c == '}') {
            if (i + 1 >= fmt.len or fmt[i + 1] != '}') return null;
            res.raw[res.raw_len] = '}';
            res.raw_len += 1;
            i += 2;
            continue;
        }
        if (c < 0x20 or c > 0x7e) return null;
        res.raw[res.raw_len] = c;
        res.raw_len += 1;
        i += 1;
    }
    if (res.arg_count != field_types.len) return null;
    return res;
}

fn writeScopeHeader(out: []u8, comptime scope: []const u8, comptime scope_id: ?u8) usize {
    if (scope_id) |id| {
        out[0] = id;
        return 1;
    }
    out[0] = scope_inline_marker;
    @memcpy(out[1 .. 1 + scope.len], scope);
    out[1 + scope.len] = op_scope_sep;
    return 1 + scope.len + 1;
}

fn matchPhraseAt(comptime raw: []const u8, pos: usize) ?struct { code: u8, len: usize } {
    if (pos + 1 >= raw.len) return null;
    const second = raw[pos + 1];
    const bucket = phrase_buckets[raw[pos]];
    for (bucket[0]..bucket[1]) |idx| {
        const start = phrase_offsets[idx];
        const plen = phrase_offsets[idx + 1] - start;
        if (pos + plen > raw.len or phrase_blob[start + 1] != second) continue;
        if (std.mem.eql(u8, raw[pos + 2 .. pos + plen], phrase_blob[start + 2 .. start + plen])) {
            return .{ .code = phraseCodeForIdx(idx), .len = plen };
        }
    }
    return null;
}

fn writeCompressedPhrases(out: []u8, comptime raw: []const u8) usize {
    var out_len: usize = 0;
    var pos: usize = 0;
    while (pos < raw.len) {
        if (matchPhraseAt(raw, pos)) |m| {
            out[out_len] = m.code;
            out_len += 1;
            pos += m.len;
        } else {
            out[out_len] = raw[pos];
            out_len += 1;
            pos += 1;
        }
    }
    return out_len;
}

fn compilePackedTemplate(comptime scope: []const u8, comptime event: ?[]const u8, comptime fmt: []const u8, comptime Args: type) ?CompiledTemplate {
    @setEvalBranchQuota(500_000);
    const info = @typeInfo(Args).@"struct";
    if (!info.is_tuple or info.field_types.len > max_packed_args) return null;
    if (!isPrintableAscii(scope)) return null;
    if (event) |ev| {
        if (!isPrintableAscii(ev)) return null;
    }

    const parsed = parseFormatBody(fmt, info.field_types) orelse return null;
    const raw_slice = parsed.raw[0..parsed.raw_len];
    const scope_id = findScopeId(scope);
    const scope_hdr_len: usize = if (scope_id != null) 1 else 1 + scope.len + 1;
    const ev_hdr_len: usize = if (event) |ev| ev.len + 1 else 0;

    var out: [scope_hdr_len + ev_hdr_len + parsed.raw_len]u8 = undefined;
    var out_len: usize = writeScopeHeader(&out, scope, scope_id);
    if (event) |ev| {
        out_len += writeCompressedPhrases(out[out_len..], ev);
        out[out_len] = op_event_sep;
        out_len += 1;
    }
    out_len += writeCompressedPhrases(out[out_len..], raw_slice);

    const final_len = out_len;
    const final_const: [final_len:0]u8 = blk: {
        var arr: [final_len:0]u8 = undefined;
        @memcpy(arr[0..final_len], out[0..final_len]);
        arr[final_len] = 0;
        break :blk arr;
    };
    verifyPackedTemplate(final_const[0..final_len], scope, event, raw_slice);
    const static = struct {
        const bytes: [final_len:0]u8 = final_const;
    };
    return .{
        .tmpl = &static.bytes,
        .word_count = parsed.word_count,
        .arg_count = parsed.arg_count,
        .kinds = parsed.kinds,
    };
}

fn verifyPackedTemplate(
    comptime tmpl: []const u8,
    comptime expected_scope: []const u8,
    comptime expected_event: ?[]const u8,
    comptime expected_raw: []const u8,
) void {
    for (tmpl) |b| {
        if (b == 0) @compileError("debug_trace: packed template contains interior NUL byte");
    }

    var offset: usize = 0;
    const got_scope: []const u8 = if (tmpl[0] == scope_inline_marker) blk: {
        var sep: usize = 1;
        while (sep < tmpl.len and tmpl[sep] != op_scope_sep) : (sep += 1) {}
        if (sep >= tmpl.len) @compileError("debug_trace: missing inline scope separator");
        offset = sep + 1;
        break :blk tmpl[1..sep];
    } else blk: {
        offset = 1;
        break :blk lookupScope(tmpl[0]);
    };
    if (!std.mem.eql(u8, got_scope, expected_scope)) {
        @compileError("debug_trace: scope round-trip mismatch");
    }

    if (expected_event) |ev| {
        var sep: usize = offset;
        while (sep < tmpl.len and tmpl[sep] != op_event_sep) : (sep += 1) {}
        if (sep >= tmpl.len) @compileError("debug_trace: missing event separator");
        verifyCompressedSlice(tmpl[offset..sep], ev);
        offset = sep + 1;
    }

    verifyCompressedSlice(tmpl[offset..], expected_raw);
}

fn verifyCompressedSlice(comptime encoded: []const u8, comptime expected: []const u8) void {
    var raw_pos: usize = 0;
    for (encoded) |c| {
        if (phraseIdxForCode(c)) |idx| {
            const phrase = phrase_blob[phrase_offsets[idx]..phrase_offsets[idx + 1]];
            if (raw_pos + phrase.len > expected.len) {
                @compileError("debug_trace: compressed phrase round-trip mismatch");
            }
            for (phrase, 0..) |pb, k| {
                if (expected[raw_pos + k] != pb) {
                    @compileError("debug_trace: compressed phrase round-trip mismatch");
                }
            }
            raw_pos += phrase.len;
        } else {
            if (raw_pos >= expected.len or expected[raw_pos] != c) {
                @compileError("debug_trace: literal/opcode round-trip mismatch");
            }
            raw_pos += 1;
        }
    }
    if (raw_pos != expected.len) {
        @compileError("debug_trace: decoded template length mismatch");
    }
}

inline fn packWords(comptime t: CompiledTemplate, args: anytype) [t.word_count]u64 {
    var words: [t.word_count]u64 = undefined;
    comptime var wi: usize = 0;
    inline for (0..t.arg_count) |i| {
        const val = args[i];
        switch (t.kinds[i]) {
            .str => {
                const s: []const u8 = val;
                words[wi] = @intFromPtr(s.ptr);
                words[wi + 1] = s.len;
                wi += 2;
            },
            .enum_tag => {
                const s: []const u8 = @tagName(val);
                words[wi] = @intFromPtr(s.ptr);
                words[wi + 1] = s.len;
                wi += 2;
            },
            .error_name => {
                words[wi] = @intFromError(val);
                wi += 1;
            },
            .u64_val => {
                words[wi] = @intCast(val);
                wi += 1;
            },
            .i64_val => {
                words[wi] = @bitCast(@as(i64, @intCast(val)));
                wi += 1;
            },
            .bool_val => {
                words[wi] = @intFromBool(val);
                wi += 1;
            },
        }
    }
    return words;
}

pub fn logf(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    if (comptime compilePackedTemplate(scope, null, fmt, @TypeOf(args))) |t| {
        const words = packWords(t, args);
        switch (t.word_count) {
            0 => emitPackedLog0(t.tmpl),
            1 => emitPackedLog1(t.tmpl, words[0]),
            2 => emitPackedLog2(t.tmpl, words[0], words[1]),
            3 => emitPackedLog3(t.tmpl, words[0], words[1], words[2]),
            4 => emitPackedLog4(t.tmpl, words[0], words[1], words[2], words[3]),
            5 => emitPackedLog5(t.tmpl, words[0], words[1], words[2], words[3], words[4]),
            6 => emitPackedLog6(t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5]),
            7 => emitPackedLog7(t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5], words[6]),
            else => emitPackedLogN(t.tmpl, &words),
        }
        return;
    }
    logfDynamic(scope, fmt, args);
}

pub fn logfDynamic(scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    var line: TraceLine = undefined;
    if (!line.begin(scope)) return;
    line.print(fmt, args);
    line.end();
}

pub fn eventf(comptime scope: []const u8, comptime event: []const u8, ctx: TraceContext, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    if (comptime compilePackedTemplate(scope, event, fmt, @TypeOf(args))) |t| {
        const words = packWords(t, args);
        switch (t.word_count) {
            0 => emitPackedEvent0(&ctx, t.tmpl),
            1 => emitPackedEvent1(&ctx, t.tmpl, words[0]),
            2 => emitPackedEvent2(&ctx, t.tmpl, words[0], words[1]),
            3 => emitPackedEvent3(&ctx, t.tmpl, words[0], words[1], words[2]),
            4 => emitPackedEvent4(&ctx, t.tmpl, words[0], words[1], words[2], words[3]),
            5 => emitPackedEvent5(&ctx, t.tmpl, words[0], words[1], words[2], words[3], words[4]),
            6 => emitPackedEvent6(&ctx, t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5]),
            else => emitPackedEventN(&ctx, t.tmpl, &words),
        }
        return;
    }
    eventfDynamic(scope, event, ctx, fmt, args);
}

pub fn eventfDynamic(scope: []const u8, event: []const u8, ctx: TraceContext, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    var line: TraceLine = undefined;
    if (!line.beginEvent(scope, event, ctx, fmt.len != 0)) return;
    if (fmt.len != 0) line.print(fmt, args);
    line.end();
}

noinline fn emitPackedLog0(tmpl: [*:0]const u8) void {
    if (!enabled_atomic.load(.acquire)) return;
    const empty: [0]u64 = .{};
    emitPackedLogWords(tmpl, &empty);
}

noinline fn emitPackedLog1(tmpl: [*:0]const u8, w0: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [1]u64{w0};
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog2(tmpl: [*:0]const u8, w0: u64, w1: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [2]u64{ w0, w1 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog3(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [3]u64{ w0, w1, w2 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog4(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [4]u64{ w0, w1, w2, w3 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog5(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [5]u64{ w0, w1, w2, w3, w4 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog6(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [6]u64{ w0, w1, w2, w3, w4, w5 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog7(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64, w6: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [7]u64{ w0, w1, w2, w3, w4, w5, w6 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLogN(tmpl: [*:0]const u8, words: [*]const u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    emitPackedLogWords(tmpl, words);
}

noinline fn emitPackedLogWords(tmpl: [*:0]const u8, words: [*]const u64) void {
    const decoded = decodeScope(tmpl);
    var line: TraceLine = undefined;
    if (!line.begin(decoded.scope)) return;
    if (!line.failed) {
        writePackedTemplate(&line.out.writer, std.mem.span(decoded.rest), words) catch {
            line.failed = true;
        };
    }
    line.end();
}

noinline fn emitPackedEvent0(ctx: *const TraceContext, tmpl: [*:0]const u8) void {
    if (!enabled_atomic.load(.acquire)) return;
    const empty: [0]u64 = .{};
    emitPackedEventWords(ctx.*, tmpl, &empty);
}

noinline fn emitPackedEvent1(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [1]u64{w0};
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent2(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [2]u64{ w0, w1 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent3(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [3]u64{ w0, w1, w2 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent4(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [4]u64{ w0, w1, w2, w3 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent5(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [5]u64{ w0, w1, w2, w3, w4 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent6(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [6]u64{ w0, w1, w2, w3, w4, w5 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEventN(ctx: *const TraceContext, tmpl: [*:0]const u8, words: [*]const u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    emitPackedEventWords(ctx.*, tmpl, words);
}

noinline fn emitPackedEventWords(ctx: TraceContext, tmpl: [*:0]const u8, words: [*]const u64) void {
    const decoded = decodeScope(tmpl);
    var line: TraceLine = undefined;
    if (!line.begin(decoded.scope)) return;
    if (!line.failed) {
        var sep: usize = 0;
        while (decoded.rest[sep] != 0 and decoded.rest[sep] != op_event_sep) : (sep += 1) {}
        const fmt_tmpl = if (decoded.rest[sep] == op_event_sep) decoded.rest + sep + 1 else decoded.rest + sep;
        line.appendPackedEvent(decoded.rest[0..sep], ctx, fmt_tmpl, words) catch {
            line.failed = true;
        };
    }
    line.end();
}

var test_deferred_error_name_calls = std.atomic.Value(usize).init(0);

fn testDeferredErrorNameCount() usize {
    return test_deferred_error_name_calls.load(.monotonic);
}

fn errorNameFromWord(word: u64) []const u8 {
    if (comptime @import("builtin").is_test) {
        _ = test_deferred_error_name_calls.fetchAdd(1, .monotonic);
    }
    const ErrorInt = @TypeOf(@intFromError(error.OutOfMemory));
    return @errorName(@errorFromInt(@as(ErrorInt, @intCast(word))));
}

fn writeTemplateAtom(writer: *std.Io.Writer, c: u8, words: [*]const u64, wi: *usize) !void {
    switch (c) {
        op_str => {
            const raw_ptr: usize = @intCast(words[wi.*]);
            const len: usize = @intCast(words[wi.* + 1]);
            wi.* += 2;
            if (len != 0) {
                const ptr: [*]const u8 = @ptrFromInt(raw_ptr);
                try writer.writeAll(ptr[0..len]);
            }
        },
        op_err => {
            try writer.writeAll(errorNameFromWord(words[wi.*]));
            wi.* += 1;
        },
        op_u64 => {
            try writer.print("{d}", .{words[wi.*]});
            wi.* += 1;
        },
        op_i64 => {
            const v: i64 = @bitCast(words[wi.*]);
            try writer.print("{d}", .{v});
            wi.* += 1;
        },
        op_hex => {
            try writer.print("{x}", .{words[wi.*]});
            wi.* += 1;
        },
        op_bool => {
            try writer.writeAll(if (words[wi.*] != 0) "true" else "false");
            wi.* += 1;
        },
        else => try writer.writeByte(c),
    }
}

fn writePackedTemplate(writer: *std.Io.Writer, tmpl: []const u8, words: [*]const u64) !void {
    var wi: usize = 0;
    for (tmpl) |c| {
        if (phraseIdxForCode(c)) |idx| {
            const phrase = phrase_blob[phrase_offsets[idx]..phrase_offsets[idx + 1]];
            for (phrase) |p| try writeTemplateAtom(writer, p, words, &wi);
        } else {
            try writeTemplateAtom(writer, c, words, &wi);
        }
    }
}

// Keep generic trace wrappers small by centralizing line assembly here.
// Failed lines accept remaining writes but emit nothing.
const TraceLine = struct {
    out: std.Io.Writer.Allocating,
    failed: bool,

    noinline fn begin(line: *TraceLine, scope: []const u8) bool {
        if (!isScopeEnabled(scope)) return false;
        line.* = .{ .out = .init(std.heap.c_allocator), .failed = false };
        line.out.writer.print("{d} [{s}] ", .{ io_mod.milliTimestamp(), scope }) catch {
            line.failed = true;
        };
        return true;
    }

    noinline fn beginEvent(line: *TraceLine, scope: []const u8, event: []const u8, ctx: TraceContext, has_message: bool) bool {
        if (!line.begin(scope)) return false;
        if (line.failed) return true;
        line.appendEventHead(event, ctx, has_message) catch {
            line.failed = true;
        };
        return true;
    }

    fn appendEventHead(line: *TraceLine, event: []const u8, ctx: TraceContext, has_message: bool) !void {
        try line.out.writer.writeAll("event=");
        try line.out.writer.writeAll(event);
        try line.appendEventTail(ctx, has_message);
    }

    fn appendPackedEvent(line: *TraceLine, event: []const u8, ctx: TraceContext, fmt_tmpl: [*:0]const u8, words: [*]const u64) !void {
        try line.out.writer.writeAll("event=");
        try writePackedTemplate(&line.out.writer, event, words);
        const has_message = fmt_tmpl[0] != 0;
        try line.appendEventTail(ctx, has_message);
        if (has_message) try writePackedTemplate(&line.out.writer, std.mem.span(fmt_tmpl), words);
    }

    fn appendEventTail(line: *TraceLine, ctx: TraceContext, has_message: bool) !void {
        if (ctx.turn_id != 0) try line.out.writer.print(" turn_id={d}", .{ctx.turn_id});
        if (ctx.step_id != 0) try line.out.writer.print(" step_id={d}", .{ctx.step_id});
        if (ctx.subagent_id != 0) try line.out.writer.print(" subagent_id={d}", .{ctx.subagent_id});
        if (has_message) try line.out.writer.writeByte(' ');
    }

    fn print(line: *TraceLine, comptime fmt: []const u8, args: anytype) void {
        if (line.failed) return;
        line.out.writer.print(fmt, args) catch {
            line.failed = true;
        };
    }

    noinline fn end(line: *TraceLine) void {
        defer line.out.deinit();
        if (line.failed) return;
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer mem_utils.deinit_arena_ref(&arena);
        const masked = text_utils.maskSecretsCutShortQuiet(arena.allocator(), line.out.written()) catch return;
        var safe: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer safe.deinit();
        writeTerminalSafeTraceLine(&safe.writer, masked) catch return;
        safe.writer.writeByte('\n') catch return;
        writeLine(safe.written());
    }
};

fn writeTerminalSafeTraceLine(writer: *std.Io.Writer, raw: []const u8) !void {
    const marker = "...";
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        const encoded_len: usize = if (byte >= 0x20 and byte <= 0x7e) 1 else 4;
        if (writer.buffered().len + encoded_len + marker.len > max_trace_line_bytes) {
            try writer.writeAll(marker);
            return;
        }
        if (encoded_len == 1) {
            try writer.writeByte(byte);
        } else {
            try writer.print("\\x{x:0>2}", .{byte});
        }
    }
}

pub fn preview(text: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line_end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    const first_line = std.mem.trimEnd(u8, trimmed[0..line_end], "\r");
    if (first_line.len <= max_len) return first_line;
    return first_line[0..max_len];
}

pub fn terminalPreview(buf: []u8, text: []const u8) []const u8 {
    if (buf.len == 0) return buf[0..0];

    const first_line = preview(text, 512);
    var in_idx: usize = 0;
    var out_idx: usize = 0;
    while (in_idx < first_line.len and out_idx < buf.len) {
        const byte = first_line[in_idx];
        if (byte == 0x1b) {
            in_idx = skipTerminalEscape(first_line, in_idx);
            continue;
        }

        buf[out_idx] = if (byte == '\r' or byte == '\n' or byte == '\t')
            ' '
        else if (byte < 0x20 or byte == 0x7f)
            '?'
        else
            byte;
        out_idx += 1;
        in_idx += 1;
    }
    return buf[0..out_idx];
}

fn skipTerminalEscape(text: []const u8, start: usize) usize {
    if (start + 1 >= text.len) return start + 1;

    const introducer = text[start + 1];
    if (introducer == '[') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            const byte = text[i];
            if (byte >= 0x40 and byte <= 0x7e) return i + 1;
        }
        return text.len;
    }

    if (introducer == ']') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    // An ESC before a multi-byte character drops only the ESC, so the character's lead byte stays with the rest of it
    // (the same rule as `display_width.ansiSequenceEnd`).
    return if (introducer < 0x80) start + 2 else start + 1;
}

pub fn keylessJsonPreview(alloc: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return alloc.dupe(u8, "<empty>");

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        return alloc.print("<invalid-json bytes={d}>", .{text.len});
    };
    defer parsed.deinit();

    return keylessJsonValuePreview(alloc, parsed.value);
}

pub fn keylessJsonValuePreview(alloc: Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeRedactedJsonValuePreview(&out.writer, value, 0);
    return out.toOwnedSlice();
}

fn writeRedactedJsonValuePreview(
    writer: anytype,
    value: std.json.Value,
    depth: usize,
) !void {
    switch (value) {
        .object => |object| {
            if (depth >= 2) {
                try writer.print("<object_fields={d}>", .{object.count()});
                return;
            }

            try writer.print("<object_fields={d}", .{object.count()});
            if (object.count() > 0) {
                try writer.writeAll(" values=[");
                var it = object.iterator();
                var written: usize = 0;
                while (it.next()) |entry| {
                    if (written > 0) try writer.writeByte(',');
                    if (written >= 6) {
                        try writer.writeAll("...");
                        break;
                    }
                    try writeRedactedJsonValuePreview(writer, entry.value_ptr.*, depth + 1);
                    written += 1;
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('>');
        },
        .array => |array| try writer.print("<array_len={d}>", .{array.items.len}),
        .string => |string| try writer.print("<string_bytes={d}>", .{string.len}),
        .integer, .float, .number_string => try writer.writeAll("<number>"),
        .bool => try writer.writeAll("<bool>"),
        .null => try writer.writeAll("<null>"),
    }
}

pub fn resetForTest() void {
    shutdown();
    next_turn_id.store(1, .seq_cst);
    next_step_id.store(1, .seq_cst);
    next_subagent_id.store(1, .seq_cst);
}

pub fn configureForTest(alloc: Allocator, path: []const u8) !void {
    const owned = try alloc.dupe(u8, path);
    defer alloc.free(owned);
    try configure(.{ .file_path = owned });
}

pub fn configureForTestWithScopes(alloc: Allocator, path: []const u8, scope_filter: []const u8) !void {
    const owned = try alloc.dupe(u8, path);
    defer alloc.free(owned);
    try configure(.{ .file_path = owned, .scope_filter = scope_filter });
}

/// A test's own trace file in a temporary directory. `start` resets and
/// configures `debug_trace` for `scope`; `deinit` resets it, frees `path`, and
/// removes the temporary directory.
pub const TestTraceFile = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    pub fn start(alloc: Allocator, file_name: []const u8, scope: []const u8) !TestTraceFile {
        if (comptime !@import("builtin").is_test) @compileError("TestTraceFile is test-only");
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmpRoot(alloc, tmp);
        defer alloc.free(root);
        const path = try tmpPath(alloc, root, file_name);
        errdefer alloc.free(path);
        resetForTest();
        try configureForTestWithScopes(alloc, path, scope);
        return .{ .tmp = tmp, .path = path };
    }

    /// Reads up to `max_bytes` written so far. Caller owns the returned slice.
    pub fn read(self: *const TestTraceFile, alloc: Allocator, max_bytes: usize) ![]u8 {
        if (comptime !@import("builtin").is_test) @compileError("TestTraceFile is test-only");
        const zio = io_mod.getIo();
        var file = try std.Io.Dir.openFileAbsolute(zio, self.path, .{});
        defer file.close(zio);
        return io_mod.readFileToEnd(alloc, &file, max_bytes);
    }

    /// Stops the trace and reads up to `max_bytes`. Caller owns the returned slice.
    pub fn finish(self: *const TestTraceFile, alloc: Allocator, max_bytes: usize) ![]u8 {
        if (comptime !@import("builtin").is_test) @compileError("TestTraceFile is test-only");
        shutdown();
        return self.read(alloc, max_bytes);
    }

    pub fn deinit(self: *TestTraceFile, alloc: Allocator) void {
        if (comptime !@import("builtin").is_test) @compileError("TestTraceFile is test-only");
        resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

pub fn configure(options: Options) !void {
    if (comptime !trace_compiled_in) return;
    const zio = io_mod.getIo();
    var refused: ?anyerror = null;
    {
        state_mutex.lockUncancelable(zio);
        defer state_mutex.unlock(zio);

        if (state.configured) return;
        state.configured = true;
        state.stderr_enabled = options.stderr_enabled;

        if (options.file_path) |path| {
            if (prepareTraceFile(zio, path)) |_| {
                state.file_path = std.heap.c_allocator.dupe(u8, path) catch null;
            } else |err| {
                // The file sink stays off, and the stderr sink below still starts.
                refused = err;
            }
        }
        if (options.scope_filter) |filter| {
            const trimmed = std.mem.trim(u8, filter, " \t\r\n");
            if (trimmed.len > 0) state.scope_filter = try std.heap.c_allocator.dupe(u8, trimmed);
        }

        state.enabled = state.stderr_enabled or state.file_path != null;
        enabled_atomic.store(state.enabled, .release);
    }
    // logf takes state_mutex itself, so it runs after the lock is released. It
    // writes only when tracing is on, so a refusal with tracing off stays silent.
    if (refused) |err| logf("core", "trace log file refused err={s}", .{@errorName(err)});
}

/// Opens the trace file for appending and creates it when missing. It is refused
/// unless it is a regular file, so a FIFO or a device never blocks startup.
fn prepareTraceFile(zio: std.Io, path: []const u8) !void {
    try ensureParentDir(path);
    var file = try io_mod.openRegularFileForAppendAbsolute(path, .follow);
    defer file.close(zio);
    rotateIfTooLargeFile(zio, file, default_log_max_bytes);
}

/// Truncates the open trace file once it passes `max_bytes`. The size is read and
/// the file is cut through the same descriptor, so they cannot disagree.
fn rotateIfTooLargeFile(zio: std.Io, file: std.Io.File, max_bytes: u64) void {
    const stat = file.stat(zio) catch return;
    if (stat.size <= max_bytes) return;
    // A failed truncate keeps the old contents; logging goes on.
    file.setLength(zio, 0) catch {};
}

pub fn isScopeEnabled(scope: []const u8) bool {
    if (comptime !trace_compiled_in) return false;
    if (!enabled_atomic.load(.acquire)) return false;
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);
    if (!state.enabled) return false;
    const filter = state.scope_filter orelse return true;
    return scopeFilterAllows(filter, scope);
}

fn writeLine(line: []const u8) void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (!state.enabled) return;

    if (state.stderr_enabled) {
        std.debug.print("{s}", .{line});
    }
    if (state.file_path) |path| {
        appendLineToFile(zio, path, line, &state.lock_dropped);
    }
}

fn appendLineToFile(zio: std.Io, path: []const u8, line: []const u8, lock_dropped: *u64) void {
    // The open and the write are cancelation points that drop the line on `error.Canceled` and use up the cancel
    // meant for the calling task; blocked, the cancel waits for the task's next cancelation point.
    const before = zio.swapCancelProtection(.blocked);
    defer _ = zio.swapCancelProtection(before);
    var file = io_mod.openRegularFileForAppendAbsolute(path, .follow) catch return;
    defer file.close(zio);
    if (!(file.tryLock(zio, .exclusive) catch return)) {
        if (lock_dropped.* > 0) {
            lock_dropped.* +|= 1;
            return;
        }
        const deadline = io_mod.awakeMilliTimestamp() +| 20;
        while (!(file.tryLock(zio, .exclusive) catch return)) {
            if (io_mod.awakeMilliTimestamp() >= deadline) {
                lock_dropped.* = 1;
                return;
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
    }
    defer file.unlock(zio);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    if (lock_dropped.* > 0) {
        var buf: [128]u8 = undefined;
        const note = fmt_rt.bufPrint(&buf, "{d} [trace] event=trace_lines_dropped count={d} reason=lock_busy\n", .{ io_mod.milliTimestamp(), lock_dropped.* }) catch "";
        if (note.len > 0) file.writeStreamingAll(zio, note) catch {};
        lock_dropped.* = 0;
    }
    // A failed write loses one trace line; the trace is best effort.
    file.writeStreamingAll(zio, line) catch {};
}

fn loadOptionsFromEnv(alloc: Allocator, workspace_root: []const u8) !Options {
    const trace_log = loadOptionalEnv("FX_TRACE_LOG");
    const trace_flag = loadOptionalEnv("FX_TRACE");
    const trace_stderr = loadOptionalEnv("FX_TRACE_STDERR");
    const trace_scopes = loadOptionalEnv("FX_TRACE_SCOPES");
    const stderr_enabled = isTruthy(trace_stderr);

    if (trace_log) |raw_path| {
        const resolved = try resolveLogPath(alloc, workspace_root, raw_path);
        return .{ .file_path = resolved, .stderr_enabled = stderr_enabled, .scope_filter = trace_scopes };
    }

    if (isTruthy(trace_flag)) {
        return .{
            .file_path = try defaultLogPath(alloc),
            .stderr_enabled = stderr_enabled,
            .scope_filter = trace_scopes,
        };
    }

    return .{ .stderr_enabled = stderr_enabled, .scope_filter = trace_scopes };
}

fn loadOptionalEnv(name: []const u8) ?[]const u8 {
    return io_mod.getenv(name);
}

fn isTruthy(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn scopeFilterAllows(filter: []const u8, scope: []const u8) bool {
    var rest = filter;
    while (true) {
        const next_comma = std.mem.findScalar(u8, rest, ',');
        const raw_part = if (next_comma) |idx| rest[0..idx] else rest;
        const part = std.mem.trim(u8, raw_part, " \t\r\n");
        if (part.len > 0 and std.mem.eql(u8, part, scope)) return true;
        if (next_comma) |idx| {
            rest = rest[idx + 1 ..];
        } else {
            return false;
        }
    }
}

fn resolveLogPath(alloc: Allocator, workspace_root: []const u8, raw_path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidTracePath;
    if (std.Io.Dir.path.isAbsolute(trimmed)) return alloc.dupe(u8, trimmed);
    return std.Io.Dir.path.join(alloc, &.{ workspace_root, trimmed });
}

fn defaultLogPath(alloc: Allocator) ![]u8 {
    if (io_mod.homeDir()) |home| {
        return defaultLogPathForHome(alloc, home);
    }
    return fallbackLogPathForMillis(alloc, io_mod.milliTimestamp());
}

fn defaultLogPathForHome(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.traceLogPath(alloc, home);
}

fn fallbackLogPathForMillis(alloc: Allocator, millis: i64) ![]u8 {
    return alloc.print("/tmp/fx-trace-{d}.log", .{millis});
}

fn ensureParentDir(path: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path) orelse return;
    try io_mod.makeDirRecursive(parent);
}

fn tmpRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn tmpPath(alloc: Allocator, root: []const u8, name: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ root, name });
}

fn readFileForTest(alloc: Allocator, path: []const u8) ![]u8 {
    const zio = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(zio, path, .{});
    defer file.close(zio);
    return io_mod.readFileToEnd(alloc, &file, 8192);
}

test "isTruthy parses accepted and rejected values" {
    try std.testing.expect(isTruthy("1"));
    try std.testing.expect(isTruthy("true"));
    try std.testing.expect(isTruthy("YES"));
    try std.testing.expect(isTruthy("on"));
    try std.testing.expect(!isTruthy("0"));
    try std.testing.expect(!isTruthy(""));
    try std.testing.expect(!isTruthy(" \t\r\n"));
    try std.testing.expect(!isTruthy(null));
}

test "home default log path uses fx logs directory" {
    const alloc = std.testing.allocator;
    const path = try defaultLogPathForHome(alloc, "/tmp/fake-home");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/logs/trace.log", path);
}

test "fallback default log path uses tmp trace path" {
    const alloc = std.testing.allocator;
    const path = try fallbackLogPathForMillis(alloc, 12345);
    defer alloc.free(path);
    try std.testing.expectEqualStrings("/tmp/fx-trace-12345.log", path);
}

test "trace logger writes configured file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);
    logf("test", "hello {d}", .{42});

    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "[test] hello 42") != null);
}

test "trace logger filters scopes and writes structured events" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "scoped-trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTestWithScopes(alloc, path, "agent, tool");
    logf("agent", "human line", .{});
    logf("worker", "filtered line", .{});
    eventf("tool", "execution_start", .{ .turn_id = 7, .step_id = 11 }, "name={s}", .{"read_file"});

    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "[agent] human line") != null);
    try std.testing.expect(std.mem.find(u8, trace, "[worker] filtered line") == null);
    try std.testing.expect(std.mem.find(u8, trace, "[tool] event=execution_start turn_id=7 step_id=11 name=read_file") != null);
}

test "trace id generators reset for tests" {
    resetForTest();
    try std.testing.expectEqual(@as(u64, 1), nextTurnId());
    try std.testing.expectEqual(@as(u64, 2), nextTurnId());
    try std.testing.expectEqual(@as(u64, 1), nextStepId());
    resetForTest();
    try std.testing.expectEqual(@as(u64, 1), nextTurnId());
}

test "keylessJsonPreview reports shape without keys or values" {
    const alloc = std.testing.allocator;
    const preview_text = try keylessJsonPreview(alloc, "{\"FX_DYNAMIC_PATH\":\"secret.txt\",\"FX_DYNAMIC_CONTENT\":\"very secret\",\"nested\":{\"FX_DYNAMIC_TOKEN\":\"abc\"}}");
    defer alloc.free(preview_text);

    try std.testing.expectEqualStrings(
        "<object_fields=3 values=[<string_bytes=10>,<string_bytes=11>,<object_fields=1 values=[<string_bytes=3>]>]>",
        preview_text,
    );
    try std.testing.expect(std.mem.find(u8, preview_text, "FX_DYNAMIC_PATH") == null);
    try std.testing.expect(std.mem.find(u8, preview_text, "FX_DYNAMIC_CONTENT") == null);
    try std.testing.expect(std.mem.find(u8, preview_text, "FX_DYNAMIC_TOKEN") == null);
    try std.testing.expect(std.mem.find(u8, preview_text, "secret.txt") == null);
    try std.testing.expect(std.mem.find(u8, preview_text, "very secret") == null);
    try std.testing.expect(std.mem.find(u8, preview_text, "abc") == null);
}

test "keylessJsonPreview and keylessJsonValuePreview cover nested objects arrays depth limit and secrets" {
    const alloc = std.testing.allocator;

    const empty_preview = try keylessJsonPreview(alloc, "");
    defer alloc.free(empty_preview);
    try std.testing.expectEqualStrings("<empty>", empty_preview);

    const invalid_preview = try keylessJsonPreview(alloc, "{not-json");
    defer alloc.free(invalid_preview);
    try std.testing.expectEqualStrings("<invalid-json bytes=9>", invalid_preview);

    const empty_obj = try keylessJsonPreview(alloc, "{}");
    defer alloc.free(empty_obj);
    try std.testing.expectEqualStrings("<object_fields=0>", empty_obj);

    const nested_json =
        "{\"api_key\":\"sk-live-secret\",\"items\":[1,\"tok\",true],\"nested\":{\"secret_box\":{\"deep_token\":\"xyz\",\"n\":2}},\"count\":42,\"ok\":false,\"none\":null}";
    const nested_preview = try keylessJsonPreview(alloc, nested_json);
    defer alloc.free(nested_preview);
    try std.testing.expectEqualStrings(
        "<object_fields=6 values=[<string_bytes=14>,<array_len=3>,<object_fields=1 values=[<object_fields=2>]>,<number>,<bool>,<null>]>",
        nested_preview,
    );
    try std.testing.expect(std.mem.find(u8, nested_preview, "sk-live-secret") == null);
    try std.testing.expect(std.mem.find(u8, nested_preview, "deep_token") == null);
    try std.testing.expect(std.mem.find(u8, nested_preview, "xyz") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, nested_json, .{});
    defer parsed.deinit();
    const value_preview = try keylessJsonValuePreview(alloc, parsed.value);
    defer alloc.free(value_preview);
    try std.testing.expectEqualStrings(nested_preview, value_preview);

    const wide_preview = try keylessJsonPreview(alloc, "{\"a\":1,\"b\":2,\"c\":3,\"d\":4,\"e\":5,\"f\":6,\"g\":7}");
    defer alloc.free(wide_preview);
    try std.testing.expectEqualStrings(
        "<object_fields=7 values=[<number>,<number>,<number>,<number>,<number>,<number>,...]>",
        wide_preview,
    );
}

test "preview trims and keeps first line" {
    try std.testing.expectEqualStrings("first", preview(" \t\nfirst\nsecond\n ", 128));
}

test "preview trims trailing carriage return for CRLF input" {
    try std.testing.expectEqualStrings("first", preview("first\r\nsecond", 128));
}

test "preview clamps by byte length" {
    try std.testing.expectEqualStrings("abcd", preview("abcdef", 4));
}

test "preview returns borrowed slice" {
    const input: []const u8 = "  borrowed  ";
    const result = preview(input, 128);
    const input_start = @intFromPtr(input.ptr);
    const input_end = input_start + input.len;
    const result_start = @intFromPtr(result.ptr);
    try std.testing.expect(result_start >= input_start);
    try std.testing.expect(result_start < input_end);
}

test "terminalPreview strips common terminal controls" {
    var buf: [64]u8 = undefined;
    const result = terminalPreview(buf[0..], "hi \x1b[31mred\x1b[0m \x1b]8;;https://example.com\x07link\x1b]8;;\x07\nnext");
    try std.testing.expectEqualStrings("hi red link", result);
}

test "terminalPreview drops only the ESC before a multi-byte character, so the line stays valid UTF-8" {
    var buf: [64]u8 = undefined;
    const result = terminalPreview(buf[0..], "a\x1b\xd0\xafb \x1b\xe2\x82\xac");
    try std.testing.expectEqualStrings("a\xd0\xafb \xe2\x82\xac", result);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result));
}

test "terminalPreview keeps each ESC row's bytes and drops only the escape" {
    const rows = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\x1b\xf0\x9f\x98\x80", .expected = "\xf0\x9f\x98\x80" },
        .{ .input = "\x1bA\xd0\xaf", .expected = "\xd0\xaf" },
        .{ .input = "\x1b\x7f", .expected = "" },
        .{ .input = "\x1b\x80", .expected = "\x80" },
        .{ .input = "\x1b", .expected = "" },
        .{ .input = "a\x7fb", .expected = "a?b" },
        .{ .input = "a\x01b", .expected = "a?b" },
        .{ .input = "a\tb", .expected = "a b" },
    };
    for (rows) |row| {
        var buf: [64]u8 = undefined;
        const result = terminalPreview(buf[0..], row.input);
        try std.testing.expectEqualStrings(row.expected, result);
        for (result) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
        if (std.unicode.utf8ValidateSlice(row.input)) {
            try std.testing.expect(std.unicode.utf8ValidateSlice(result));
        }
    }
}

test "terminalPreview on fuzzed bytes shows no control byte and keeps valid text valid" {
    try std.testing.fuzz({}, fuzzTerminalPreview, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b",
        }) ++ @import("fuzz_corpus").terminal_preview.*),
    });
}

test "every saved input of the terminal_preview fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").terminal_preview, terminal_preview_buffer_bytes);
}

/// The most bytes of an input that `fuzzTerminalPreview` reads. A saved input past it
/// reads as empty.
const terminal_preview_buffer_bytes = 600;

fn fuzzTerminalPreview(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [terminal_preview_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input_buffer));
    const text = input_buffer[0..len];

    var out_buffer: [512]u8 = undefined;
    const result = terminalPreview(out_buffer[0..], text);
    for (result) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    if (std.unicode.utf8ValidateSlice(preview(text, 512))) {
        try std.testing.expect(std.unicode.utf8ValidateSlice(result));
    }
}

test "trace lines encode every non-ASCII and control byte" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTerminalSafeTraceLine(
        &out.writer,
        "server=bad\n\x1b]0;owned\x07\xff",
    );
    try std.testing.expectEqualStrings(
        "server=bad\\x0a\\x1b]0;owned\\x07\\xff",
        out.written(),
    );
}

test "resolveLogPath resolves absolute and relative paths" {
    const alloc = std.testing.allocator;
    const absolute = try resolveLogPath(alloc, "/tmp/workspace", " \t/tmp/fx-absolute-trace.log\n");
    defer alloc.free(absolute);
    try std.testing.expectEqualStrings("/tmp/fx-absolute-trace.log", absolute);

    const relative = try resolveLogPath(alloc, "/tmp/workspace", "logs/trace.log");
    defer alloc.free(relative);
    const expected = try std.Io.Dir.path.join(alloc, &.{ "/tmp/workspace", "logs/trace.log" });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, relative);
}

test "resolveLogPath rejects empty trace paths" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidTracePath, resolveLogPath(alloc, "/tmp/workspace", ""));
    try std.testing.expectError(error.InvalidTracePath, resolveLogPath(alloc, "/tmp/workspace", " \t\r\n"));
}

test "configure is first config wins" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const first_path = try tmpPath(alloc, root, "first.log");
    defer alloc.free(first_path);
    const second_path = try tmpPath(alloc, root, "second.log");
    defer alloc.free(second_path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, first_path);
    try configure(.{ .file_path = second_path });
    logf("test", "first sink only", .{});

    const first_trace = try readFileForTest(alloc, first_path);
    defer alloc.free(first_trace);
    try std.testing.expect(std.mem.find(u8, first_trace, "first sink only") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, second_path, .{}));
}

test "configure enables stderr-only tracing" {
    resetForTest();
    defer resetForTest();
    try configure(.{ .stderr_enabled = true });
    try std.testing.expect(isScopeEnabled("test"));
}

test "shutdown clears state and allows reconfigure" {
    resetForTest();
    defer resetForTest();
    try configure(.{ .stderr_enabled = true });
    try std.testing.expect(isScopeEnabled("test"));
    shutdown();
    try std.testing.expect(!isScopeEnabled("test"));
    try configure(.{ .stderr_enabled = true });
    try std.testing.expect(isScopeEnabled("test"));
}

test "configureFromEnv leaves tracing disabled without env" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(io_mod.getenv("FX_TRACE_LOG") == null);
    try std.testing.expect(io_mod.getenv("FX_TRACE") == null);
    try std.testing.expect(io_mod.getenv("FX_TRACE_STDERR") == null);
    configureFromEnv(std.testing.allocator, "/tmp/workspace");
    try std.testing.expect(!isScopeEnabled("test"));
}

fn mkfifoForTest(alloc: Allocator, path: []const u8) !void {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const path_z = try alloc.allocSentinel(u8, path.len, 0);
    defer alloc.free(path_z);
    @memcpy(path_z, path);
    if (fifo_c.mkfifo(path_z, 0o600) != 0) return error.MkfifoFailed;
}

test "trace log refuses a FIFO at startup without blocking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const fifo = try tmpPath(alloc, root, "trace.fifo");
    defer alloc.free(fifo);
    try mkfifoForTest(alloc, fifo);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, fifo);
    try std.testing.expect(!isScopeEnabled("test"));
    try std.testing.expect(activeLogPath() == null);
}

test "trace log refuses a symlink to a FIFO without blocking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const fifo = try tmpPath(alloc, root, "trace.fifo");
    defer alloc.free(fifo);
    try mkfifoForTest(alloc, fifo);
    try tmp.dir.symLink(std.testing.io, fifo, "trace-link", .{});
    const link = try tmpPath(alloc, root, "trace-link");
    defer alloc.free(link);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, link);
    try std.testing.expect(!isScopeEnabled("test"));
    try std.testing.expect(activeLogPath() == null);
}

test "trace log refuses a FIFO that has a reader open" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const fifo = try tmpPath(alloc, root, "trace.fifo");
    defer alloc.free(fifo);
    try mkfifoForTest(alloc, fifo);

    // With a reader open, the write open succeeds and only the descriptor check refuses it.
    const reader_fd = try std.posix.openat(std.Io.Dir.cwd().handle, fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    var reader: std.Io.File = .{ .handle = reader_fd, .flags = .{ .nonblocking = true } };
    defer reader.close(io_mod.getIo());

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, fifo);
    try std.testing.expect(!isScopeEnabled("test"));
}

test "refused trace file still starts the stderr sink" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const fifo = try tmpPath(alloc, root, "trace.fifo");
    defer alloc.free(fifo);
    try mkfifoForTest(alloc, fifo);

    resetForTest();
    defer resetForTest();
    try configure(.{ .file_path = fifo, .stderr_enabled = true });
    try std.testing.expect(isScopeEnabled("test"));
    try std.testing.expect(activeLogPath() == null);
}

test "oversized trace log is truncated in place before the first line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "trace.log");
    defer alloc.free(path);
    const big = try alloc.alloc(u8, default_log_max_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "trace.log", .data = big });

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);
    logf("test", "after rotate", .{});

    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "[test] after rotate") != null);
    try std.testing.expect(std.mem.find(u8, trace, "xxxx") == null);
}

test "trace append refuses a FIFO that replaces the log after startup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);
    try tmp.dir.deleteFile(std.testing.io, "trace.log");
    try mkfifoForTest(alloc, path);

    // Returns at once; a blocking open here would stall every thread that logs.
    logf("test", "lost", .{});
    try std.testing.expect(isScopeEnabled("test"));
}

/// Waits for the test's cancel, which is the only thing that ends the wait, then takes that cancel again and writes
/// a trace line with it pending. The line must leave it for the task's own check.
fn logWhileCancelRequested(io: std.Io) error{Canceled}!void {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            logf("test", "written while a cancel is pending", .{});
            return io.checkCancel();
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a trace line is written and does not take the cancel that its task is waiting for" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "cancel-trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);

    var task = try io.concurrent(logWhileCancelRequested, .{io});
    // A task that has not started yet meets the cancel at its first wait, so the order of the two needs no help.
    const result = task.cancel(io);
    try std.testing.expectError(error.Canceled, result);

    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "[test] written while a cancel is pending") != null);
}

/// The cancel protection that the task has after a trace line, when it had `before` ahead of it.
fn protectionAfterLog(io: std.Io, before: std.Io.CancelProtection) std.Io.CancelProtection {
    const original = io.swapCancelProtection(before);
    defer _ = io.swapCancelProtection(original);
    logf("test", "protection is {s}", .{@tagName(before)});
    return io.swapCancelProtection(before);
}

test "a trace line leaves the task's cancel protection as it found it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "protection-trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);

    inline for (.{ std.Io.CancelProtection.unblocked, std.Io.CancelProtection.blocked }) |before| {
        var task = try io.concurrent(protectionAfterLog, .{ io, before });
        try std.testing.expectEqual(before, task.await(io));
    }
}

const cancel_wait_limit_ms: i64 = 3000;
const cancel_after_ms: i64 = 20;
// A cancel that lands just as a trace write ends is still found by the task's next check, so a single round passes
// on an unprotected logger now and then; five rounds make that pass negligible.
const cancel_rounds = 5;

fn logUntilCanceled(io: std.Io) error{ Canceled, NeverCanceled }!void {
    const started_ms = io_mod.milliTimestamp();
    while (io_mod.milliTimestamp() - started_ms < cancel_wait_limit_ms) {
        logf("test", "still running", .{});
        try io.checkCancel();
    }
    return error.NeverCanceled;
}

test "a cancel that arrives while a task writes trace lines reaches the task" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "loop-trace.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);

    for (0..cancel_rounds) |_| {
        var task = try io.concurrent(logUntilCanceled, .{io});
        // A test that fails before the cancel leaves nothing logging.
        errdefer _ = task.cancel(io) catch {};
        try io.sleep(.fromMilliseconds(cancel_after_ms), .awake);
        try std.testing.expectError(error.Canceled, task.cancel(io));
    }
}

const parent_dir_race_threads = 8;
const parent_dir_race_rounds = 100;

const ParentDirRacer = struct {
    path: []const u8,
    go: *const std.atomic.Value(bool),
    err: ?anyerror = null,

    fn run(self: *ParentDirRacer) void {
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        ensureParentDir(self.path) catch |err| {
            self.err = err;
        };
    }
};

/// Runs `ensureParentDir(path)` on several threads at once. Every thread is
/// joined before this returns, and the first error any thread got is returned.
fn ensureParentDirRace(path: []const u8) !void {
    var go = std.atomic.Value(bool).init(false);
    var racers: [parent_dir_race_threads]ParentDirRacer = undefined;
    var threads: [parent_dir_race_threads]std.Thread = undefined;
    var started: usize = 0;
    defer {
        go.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&racers, &threads) |*racer, *thread| {
        racer.* = .{ .path = path, .go = &go };
        thread.* = try std.Thread.spawn(.{}, ParentDirRacer.run, .{racer});
        started += 1;
    }
    go.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (racers) |racer| {
        if (racer.err) |err| return err;
    }
}

test "ensureParentDir: threads that create one deep trace folder at once all succeed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);

    for (0..parent_dir_race_rounds) |round| {
        const log_path = try alloc.print("{s}/round-{d}/a/b/c/trace.log", .{ root, round });
        defer alloc.free(log_path);
        try ensureParentDirRace(log_path);
        var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), std.Io.Dir.path.dirname(log_path).?, .{});
        dir.close(io_mod.getIo());
    }
}

fn formatExpectedTraceTail(
    alloc: Allocator,
    scope: []const u8,
    event: ?[]const u8,
    ctx: TraceContext,
    comptime fmt: []const u8,
    args: anytype,
) ![]u8 {
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();
    try raw.writer.print("[{s}] ", .{scope});
    if (event) |ev| {
        try raw.writer.print("event={s}", .{ev});
        if (ctx.turn_id != 0) try raw.writer.print(" turn_id={d}", .{ctx.turn_id});
        if (ctx.step_id != 0) try raw.writer.print(" step_id={d}", .{ctx.step_id});
        if (ctx.subagent_id != 0) try raw.writer.print(" subagent_id={d}", .{ctx.subagent_id});
        if (fmt.len != 0) try raw.writer.writeByte(' ');
    }
    if (fmt.len != 0) try raw.writer.print(fmt, args);

    var safe: std.Io.Writer.Allocating = .init(alloc);
    errdefer safe.deinit();
    try writeTerminalSafeTraceLine(&safe.writer, raw.written());
    return safe.toOwnedSlice();
}

fn lastTraceLineTail(trace_contents: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, trace_contents, "\n");
    const start = if (std.mem.findScalarLast(u8, trimmed, '\n')) |nl| nl + 1 else 0;
    const line = trimmed[start..];
    const space = std.mem.findScalar(u8, line, ' ') orelse return error.MissingTimestamp;
    return line[space + 1 ..];
}

fn expectLogMatchesStdPrint(
    alloc: Allocator,
    path: []const u8,
    comptime expect_packed: bool,
    comptime scope: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const is_packed = comptime (compilePackedTemplate(scope, null, fmt, @TypeOf(args)) != null);
    try std.testing.expectEqual(expect_packed, is_packed);

    logf(scope, fmt, args);
    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    const actual = try lastTraceLineTail(trace);
    const expected = try formatExpectedTraceTail(alloc, scope, null, .{}, fmt, args);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectEventMatchesStdPrint(
    alloc: Allocator,
    path: []const u8,
    comptime expect_packed: bool,
    comptime scope: []const u8,
    comptime event: []const u8,
    ctx: TraceContext,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const is_packed = comptime (compilePackedTemplate(scope, event, fmt, @TypeOf(args)) != null);
    try std.testing.expectEqual(expect_packed, is_packed);

    eventf(scope, event, ctx, fmt, args);
    const trace = try readFileForTest(alloc, path);
    defer alloc.free(trace);
    const actual = try lastTraceLineTail(trace);
    const expected = try formatExpectedTraceTail(alloc, scope, event, ctx, fmt, args);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
}

test "packed trace templates match std.Io.Writer.print across every supported specifier and arity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "diff-packed.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);

    const Mode = enum { ask, auto, full_access };
    const Tagged = union(enum) { alpha: u8, beta: []const u8 };
    const NarrowErr = error{ Boom, Denied };

    // Known first, 0x7f (former inline marker), last scopes, and unknown inline scope (0xff marker).
    try expectLogMatchesStdPrint(alloc, path, true, "session", "zero args steady state", .{});
    try expectLogMatchesStdPrint(alloc, path, true, "intercom", "scope id 0x7f", .{});
    try expectLogMatchesStdPrint(alloc, path, true, "talker", "last table scope", .{});
    try expectLogMatchesStdPrint(alloc, path, true, "custom_inline_scope", "inline scope header", .{});

    // {s}: slice, mutable slice, sentinel slice, array pointer, empty slice, control bytes.
    var mut_buf = "mutable".*;
    const mut_slice: []u8 = &mut_buf;
    const z_slice: [:0]const u8 = "sentinel";
    const empty_slice: []const u8 = "";
    const ctrl_slice: []const u8 = "a\nb\x1bc\xff";
    try expectLogMatchesStdPrint(alloc, path, true, "agent", "s={s} m={s} z={s} a={s} e={s} c={s}", .{
        @as([]const u8, "slice"), mut_slice, z_slice, "lit", empty_slice, ctrl_slice,
    });

    // {d} unsigned widths and boundaries.
    try expectLogMatchesStdPrint(alloc, path, true, "core", "u1={d} u8={d} u16={d} u32={d} u64={d} usize={d}", .{
        @as(u1, 1),
        @as(u8, std.math.maxInt(u8)),
        @as(u16, std.math.maxInt(u16)),
        @as(u32, std.math.maxInt(u32)),
        @as(u64, std.math.maxInt(u64)),
        @as(usize, 0),
    });

    // {d} signed widths and min/max boundaries.
    try expectLogMatchesStdPrint(alloc, path, true, "core", "i8={d} i16={d} i32={d} i64min={d} i64max={d} isize={d}", .{
        @as(i8, std.math.minInt(i8)),
        @as(i16, std.math.minInt(i16)),
        @as(i32, -1),
        @as(i64, std.math.minInt(i64)),
        @as(i64, std.math.maxInt(i64)),
        @as(isize, -42),
    });

    // {x}, {}, {t}, and escaped braces.
    const narrow_err: NarrowErr = error.Denied;
    const any_err: anyerror = error.OutOfMemory;
    const tagged_val: Tagged = .{ .beta = "ignored" };
    try expectLogMatchesStdPrint(alloc, path, true, "auth", "hex={x}/{x} bool={}/{} ints={}/{} tags={t}/{t}/{t}/{t} {{last={s}}}", .{
        @as(u8, 0),
        @as(u64, 0xdeadbeefcafebabe),
        true,
        false,
        @as(u32, 7),
        @as(i32, -9),
        Mode.full_access,
        tagged_val,
        narrow_err,
        any_err,
        "ok",
    });

    // Word-count dispatch coverage: 1, 2, 3, 4, 5, 6, 7, and 8+ words.
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w1={d}", .{@as(u64, 1)});
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w2={s}", .{@as([]const u8, "two")});
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w3={s} {d}", .{ @as([]const u8, "three"), @as(u64, 3) });
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w4={s} {s}", .{ @as([]const u8, "a"), @as([]const u8, "b") });
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w5={s} {s} {d}", .{ @as([]const u8, "a"), @as([]const u8, "b"), @as(u64, 5) });
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w6={s} {s} {s}", .{ @as([]const u8, "a"), @as([]const u8, "b"), @as([]const u8, "c") });
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w7={s} {s} {s} {d}", .{ @as([]const u8, "a"), @as([]const u8, "b"), @as([]const u8, "c"), @as(u64, 7) });
    try expectLogMatchesStdPrint(alloc, path, true, "mcp", "w8={s} {s} {s} {s}", .{ @as([]const u8, "a"), @as([]const u8, "b"), @as([]const u8, "c"), @as([]const u8, "d") });

    // Phrase-heavy real patterns and eventf across 0..6 and 8 words + empty fmt.
    const ctx: TraceContext = .{ .turn_id = 7, .step_id = 11, .subagent_id = 3 };
    try expectLogMatchesStdPrint(alloc, path, true, "session", "session={s} bytes={d} dropped reason={s} failed err={s}", .{
        @as([]const u8, "s-1"), @as(usize, 512), @as([]const u8, "cap"), @errorName(any_err),
    });
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "", .{}, "", .{});
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "empty_body", .{}, "", .{});
    try expectEventMatchesStdPrint(alloc, path, true, "draft", "approval_answer_dropped", ctx, "reason={s}", .{@as([]const u8, "stale")});
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev0", ctx, "static message", .{});
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev1", ctx, "n={d}", .{@as(u64, 1)});
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev2", ctx, "s={s}", .{@as([]const u8, "v")});
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev3", ctx, "s={s} n={d}", .{ @as([]const u8, "v"), @as(u64, 3) });
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev4", ctx, "a={s} b={s}", .{ @as([]const u8, "x"), @as([]const u8, "y") });
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev5", ctx, "a={s} b={s} n={d}", .{ @as([]const u8, "x"), @as([]const u8, "y"), @as(u64, 5) });
    try expectEventMatchesStdPrint(alloc, path, true, "tool", "ev6", ctx, "a={s} b={s} c={s}", .{ @as([]const u8, "x"), @as([]const u8, "y"), @as([]const u8, "z") });
    try expectEventMatchesStdPrint(alloc, path, true, "custom_ev_scope", "ev8", ctx, "a={s} b={s} c={s} d={s}", .{ @as([]const u8, "w"), @as([]const u8, "x"), @as([]const u8, "y"), @as([]const u8, "z") });
}

test "rare trace specifiers and dynamic callers fall back cleanly and match std.Io.Writer.print" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "diff-fallback.log");
    defer alloc.free(path);

    resetForTest();
    defer resetForTest();
    try configureForTest(alloc, path);

    const Source = enum { env, profile };
    const opt_int_none: ?u64 = null;
    const opt_int_some: ?u64 = 99;
    const opt_str_none: ?[]const u8 = null;
    const opt_str_some: ?[]const u8 = "key";
    const opt_enum_none: ?Source = null;
    const opt_enum_some: ?Source = .profile;

    try expectLogMatchesStdPrint(alloc, path, false, "core", "opt_d={?d}/{?d} opt_s={?s}/{?s} opt_t={?t}/{?t}", .{
        opt_int_none, opt_int_some, opt_str_none, opt_str_some, opt_enum_none, opt_enum_some,
    });
    try expectLogMatchesStdPrint(alloc, path, false, "core", "float={d:.3} pad={x:0>2} any={any} fmt=\"{f}\"", .{
        @as(f64, 12.345),
        @as(u8, 0x0a),
        [_]u8{ 1, 2 },
        std.zig.fmtString("a\"b"),
    });
    const by_val_arr: [4]u8 = "abcd".*;
    try expectLogMatchesStdPrint(alloc, path, false, "core", "comptime={d} u128={d} arr={s}", .{
        42,
        @as(u128, 123_456_789_012_345_678_901_234),
        by_val_arr,
    });
    try expectLogMatchesStdPrint(alloc, path, false, "core", "newline\nliteral", .{});
    try expectEventMatchesStdPrint(alloc, path, false, "tool", "rare_ev", .{ .turn_id = 2 }, "ms={d:.3}", .{@as(f64, 1.5)});

    // Non-tuple (named) structs fall back cleanly and match std.Io.Writer.print.
    try expectLogMatchesStdPrint(alloc, path, false, "core", "n={d}", .{ .n = @as(u64, 7) });
    try expectLogMatchesStdPrint(alloc, path, false, "core", "label={[label]s} count={[count]d}", .{
        .label = @as([]const u8, "named"),
        .count = @as(u64, 42),
    });
    try expectEventMatchesStdPrint(alloc, path, false, "tool", "named_ev", .{ .turn_id = 3 }, "n={d}", .{ .n = @as(u64, 9) });

    // Dynamic scope and event entry points.
    var dyn_scope_buf = "dynamic_scope".*;
    const dyn_scope: []const u8 = &dyn_scope_buf;
    var dyn_event_buf = "dynamic_event".*;
    const dyn_event: []const u8 = &dyn_event_buf;
    logfDynamic(dyn_scope, "v={d}", .{@as(u64, 7)});
    {
        const trace = try readFileForTest(alloc, path);
        defer alloc.free(trace);
        const actual = try lastTraceLineTail(trace);
        const expected = try formatExpectedTraceTail(alloc, dyn_scope, null, .{}, "v={d}", .{@as(u64, 7)});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
    }
    eventfDynamic(dyn_scope, dyn_event, .{ .step_id = 4 }, "s={s}", .{@as([]const u8, "ok")});
    {
        const trace = try readFileForTest(alloc, path);
        defer alloc.free(trace);
        const actual = try lastTraceLineTail(trace);
        const expected = try formatExpectedTraceTail(alloc, dyn_scope, dyn_event, .{ .step_id = 4 }, "s={s}", .{@as([]const u8, "ok")});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "packed trace {t} defers error-name lookup past enabled and scope checks and matches {s} @errorName" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "deferred-err.log");
    defer alloc.free(path);

    const NarrowErr = error{ Boom, Denied };
    const narrow_err: NarrowErr = error.Denied;
    const any_err: anyerror = error.FileNotFound;

    const compiled = comptime compilePackedTemplate("auth", null, "load failed err={t}", @TypeOf(.{any_err})) orelse
        return error.TestExpectedCompiledTemplate;
    try std.testing.expectEqual(@as(usize, 1), compiled.word_count);
    const words = packWords(compiled, .{any_err});
    try std.testing.expectEqual(@as(u64, @intFromError(any_err)), words[0]);

    resetForTest();
    defer resetForTest();

    // Disabled tracing must never resolve the error name.
    const before_disabled = testDeferredErrorNameCount();
    logf("auth", "load failed err={t}", .{any_err});
    logf("auth", "narrow err={t}", .{narrow_err});
    eventf("auth", "load_failed", .{ .turn_id = 1 }, "err={t}", .{any_err});
    try std.testing.expectEqual(before_disabled, testDeferredErrorNameCount());

    // Scope-filtered tracing must also skip resolving the error name.
    try configure(.{ .file_path = path, .scope_filter = "mcp" });
    logf("auth", "filtered err={t}", .{any_err});
    eventf("auth", "filtered_ev", .{ .step_id = 2 }, "err={t}", .{narrow_err});
    try std.testing.expectEqual(before_disabled, testDeferredErrorNameCount());

    // Enabled tracing resolves the error name and produces byte-identical output to {s} + @errorName.
    resetForTest();
    try configureForTest(alloc, path);
    const before_enabled = testDeferredErrorNameCount();

    logf("auth", "load failed step=open err={t}", .{any_err});
    const trace_t1 = try readFileForTest(alloc, path);
    defer alloc.free(trace_t1);
    const line_t1 = try lastTraceLineTail(trace_t1);

    logf("auth", "load failed step=open err={s}", .{@errorName(any_err)});
    const trace_s1 = try readFileForTest(alloc, path);
    defer alloc.free(trace_s1);
    const line_s1 = try lastTraceLineTail(trace_s1);
    try std.testing.expectEqualStrings(line_s1, line_t1);

    logf("custom_inline_scope", "narrow={t} any={t} count={d}", .{ narrow_err, any_err, @as(u64, 3) });
    const trace_t2 = try readFileForTest(alloc, path);
    defer alloc.free(trace_t2);
    const line_t2 = try lastTraceLineTail(trace_t2);

    logf("custom_inline_scope", "narrow={s} any={s} count={d}", .{ @errorName(narrow_err), @errorName(any_err), @as(u64, 3) });
    const trace_s2 = try readFileForTest(alloc, path);
    defer alloc.free(trace_s2);
    const line_s2 = try lastTraceLineTail(trace_s2);
    try std.testing.expectEqualStrings(line_s2, line_t2);

    eventf("auth", "load_failed", .{ .turn_id = 5 }, "err={t}", .{narrow_err});
    const trace_t3 = try readFileForTest(alloc, path);
    defer alloc.free(trace_t3);
    const line_t3 = try lastTraceLineTail(trace_t3);

    eventf("auth", "load_failed", .{ .turn_id = 5 }, "err={s}", .{@errorName(narrow_err)});
    const trace_s3 = try readFileForTest(alloc, path);
    defer alloc.free(trace_s3);
    const line_s3 = try lastTraceLineTail(trace_s3);
    try std.testing.expectEqualStrings(line_s3, line_t3);

    // 1 + 2 + 1 = 4 deferred error-name lookups across the three enabled {t} lines.
    try std.testing.expectEqual(before_enabled + 4, testDeferredErrorNameCount());
}

test "single_url_rule: debug trace masks URLs without recursing" {
    const alloc = std.testing.allocator;
    var tf = try TestTraceFile.start(alloc, "url-mask.log", "core");
    defer tf.deinit(alloc);
    logf("core", "seen={s}", .{"https://tok_test_DT1@example.com/y"});
    const content = try tf.finish(alloc, 8192);
    defer alloc.free(content);
    try std.testing.expect(std.mem.find(u8, content, "https://[redacted]@example.com/y") != null);
    try std.testing.expect(std.mem.find(u8, content, "tok_test_DT1") == null);
    try std.testing.expect(std.mem.find(u8, content, "secret_redacted_v1") == null);
}

test "debug_trace appendLineToFile skips without blocking when trace log flock is held" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "trace.log");
    defer alloc.free(path);

    var holder = try io_mod.openRegularFileForAppendAbsolute(path, .follow);
    defer holder.close(zio);
    try holder.lock(zio, .exclusive);
    var unlocked = false;
    defer if (!unlocked) holder.unlock(zio);

    var lock_dropped: u64 = 0;
    const started_ms = io_mod.awakeMilliTimestamp();
    appendLineToFile(zio, path, "dropped-while-locked\n", &lock_dropped);
    const first_ms = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(first_ms >= 20 and first_ms < 1_500);
    try std.testing.expectEqual(@as(u64, 1), lock_dropped);

    const latched_started_ms = io_mod.awakeMilliTimestamp();
    for (0..199) |_| {
        appendLineToFile(zio, path, "dropped-while-latched\n", &lock_dropped);
    }
    try std.testing.expect(io_mod.awakeMilliTimestamp() - latched_started_ms < 1_000);
    try std.testing.expectEqual(@as(u64, 200), lock_dropped);

    const while_locked = try readFileForTest(alloc, path);
    defer alloc.free(while_locked);
    try std.testing.expectEqual(@as(usize, 0), while_locked.len);

    holder.unlock(zio);
    unlocked = true;
    appendLineToFile(zio, path, "written-after-unlock\n", &lock_dropped);
    try std.testing.expectEqual(@as(u64, 0), lock_dropped);
    const after_unlock = try readFileForTest(alloc, path);
    defer alloc.free(after_unlock);
    const expected_tail = " [trace] event=trace_lines_dropped count=200 reason=lock_busy\nwritten-after-unlock\n";
    try std.testing.expect(std.mem.endsWith(u8, after_unlock, expected_tail));
    _ = try std.fmt.parseInt(i64, after_unlock[0 .. after_unlock.len - expected_tail.len], 10);
}

test "debug_trace appendLineToFile preserves 500 lines across 10 concurrent threads" {
    const worker_count = 10;
    const lines_per_worker = 50;
    const Worker = struct {
        zio: std.Io,
        path: []const u8,
        id: usize,
        ready: *std.atomic.Value(usize),
        go: *const std.atomic.Value(bool),
        lock_dropped: u64 = 0,

        fn run(self: *@This()) void {
            _ = self.ready.fetchAdd(1, .acq_rel);
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            var buf: [64]u8 = undefined;
            for (0..lines_per_worker) |seq| {
                const line = std.mem.print(&buf, "w{d:0>2}-s{d:0>2}-trace-payload-0123456789abcdef\n", .{ self.id, seq }) catch unreachable;
                appendLineToFile(self.zio, self.path, line, &self.lock_dropped);
            }
        }
    };

    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "contention.log");
    defer alloc.free(path);

    var ready = std.atomic.Value(usize).init(0);
    var go = std.atomic.Value(bool).init(false);
    var workers: [worker_count]Worker = undefined;
    var threads: [worker_count]std.Thread = undefined;
    var started: usize = 0;
    defer {
        go.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&workers, &threads, 0..) |*worker, *thread, id| {
        worker.* = .{ .zio = zio, .path = path, .id = id, .ready = &ready, .go = &go };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
    while (ready.load(.acquire) < worker_count) std.atomic.spinLoopHint();
    go.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    var dropped: u64 = 0;
    for (workers) |worker| dropped += worker.lock_dropped;

    var file = try std.Io.Dir.openFileAbsolute(zio, path, .{});
    defer file.close(zio);
    const content = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(content);
    try std.testing.expect(content.len > 0 and content[content.len - 1] == '\n');

    const note_mid = " [trace] event=trace_lines_dropped count=";
    const note_end = " reason=lock_busy";
    var seen: [worker_count][lines_per_worker]bool = @splat(@splat(false));
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, content[0 .. content.len - 1], '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, note_mid)) |pos| {
            _ = try std.fmt.parseInt(i64, line[0..pos], 10);
            try std.testing.expect(std.mem.endsWith(u8, line, note_end));
            const count = try std.fmt.parseInt(u64, line[pos + note_mid.len .. line.len - note_end.len], 10);
            try std.testing.expect(count >= 1);
            dropped += count;
            continue;
        }
        try std.testing.expectEqual(@as(usize, 38), line.len);
        const id = try std.fmt.parseInt(usize, line[1..3], 10);
        const seq = try std.fmt.parseInt(usize, line[5..7], 10);
        try std.testing.expect(id < worker_count and seq < lines_per_worker);
        var expected_buf: [64]u8 = undefined;
        const expected = try std.mem.print(&expected_buf, "w{d:0>2}-s{d:0>2}-trace-payload-0123456789abcdef", .{ id, seq });
        try std.testing.expectEqualStrings(expected, line);
        try std.testing.expect(!seen[id][seq]);
        seen[id][seq] = true;
        total += 1;
    }
    try std.testing.expect(total > 0);
    try std.testing.expectEqual(@as(u64, worker_count * lines_per_worker), @as(u64, total) + dropped);
}
