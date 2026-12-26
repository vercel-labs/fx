const std = @import("std");

const Allocator = std.mem.Allocator;

const BufPrintError = std.mem.PrintError;

const max_args: usize = 24;
const max_width: usize = 255;

const op_esc: u8 = 0x01;
const op_soh: u8 = 0x01;
const op_nul: u8 = 0x02;
const op_str: u8 = 0x03;
const op_u64_dec: u8 = 0x04;
const op_i64_dec: u8 = 0x05;
const op_u64_hex_lo: u8 = 0x06;
const op_u64_hex_hi: u8 = 0x07;
const op_i64_hex_lo: u8 = 0x08;
const op_i64_hex_hi: u8 = 0x09;
const op_hex_bytes_lo: u8 = 0x0a;
const op_hex_bytes_hi: u8 = 0x0b;
const op_char: u8 = 0x0c;
const op_padded: u8 = 0x0d;
const op_custom: u8 = 0x0e;

const flag_base: u8 = 0x80;
const flag_zero_fill: u8 = 0x04;

const empty_words = [1]u64{0};

const CustomFormatFn = *const fn (*const anyopaque, *std.Io.Writer) std.Io.Writer.Error!void;

const ArgKind = enum {
    slice,
    u64_val,
    i64_val,
    u8_val,
    custom_fmt,
};

const CompiledTemplate = struct {
    tmpl: [*:0]const u8,
    kinds: [max_args]ArgKind,
    arg_count: usize,
    word_count: usize,
};

const CompileResult = union(enum) {
    ok: CompiledTemplate,
    err: []const u8,
};

const ParsedPlaceholder = struct {
    spec: []const u8,
    fill: u8,
    alignment: std.fmt.Alignment,
    width: ?u8,
};

const PlaceholderResult = union(enum) {
    ok: ParsedPlaceholder,
    err: []const u8,
};

const SpecResult = union(enum) {
    ok: struct {
        op: u8,
        kind: ArgKind,
        words: usize,
    },
    err: []const u8,
};

const InvokeMode = enum {
    writer,
    alloc,
    buf,
};

pub inline fn print(writer: *std.Io.Writer, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    return invoke(.writer, writer, fmt, args);
}

pub inline fn allocPrint(alloc: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]u8 {
    return invoke(.alloc, alloc, fmt, args);
}

pub inline fn bufPrint(buf: []u8, comptime fmt: []const u8, args: anytype) BufPrintError![]u8 {
    return invoke(.buf, buf, fmt, args);
}

fn invokeReturnType(comptime mode: InvokeMode) type {
    return switch (mode) {
        .writer => std.Io.Writer.Error!void,
        .alloc => Allocator.Error![]u8,
        .buf => BufPrintError![]u8,
    };
}

inline fn invoke(comptime mode: InvokeMode, target: anytype, comptime fmt: []const u8, args: anytype) invokeReturnType(mode) {
    const ArgsType = @TypeOf(args);
    const compiled = comptime compileOrError(fmt, ArgsType);
    if (comptime compiled.word_count == 0) {
        return dispatchFormat(mode, target, compiled.tmpl, &empty_words);
    }
    const info = @typeInfo(ArgsType).@"struct";
    var words: [compiled.word_count]u64 = undefined;
    comptime var wi: usize = 0;
    inline for (0..compiled.arg_count) |idx| {
        const FieldType = info.field_types[idx];
        switch (compiled.kinds[idx]) {
            .slice => {
                // Take the address of the live `args` field (not a block-local copy) for runtime
                // by-value arrays so the slice stays valid for the full `dispatchFormat` call.
                const slice: []const u8 = switch (@typeInfo(FieldType)) {
                    .pointer => |p| switch (p.size) {
                        .slice, .one => @field(args, info.field_names[idx]),
                        .many => std.mem.span(@field(args, info.field_names[idx])),
                        else => comptime unreachable,
                    },
                    .array => if (info.field_attrs[idx].@"comptime") blk: {
                        const static = struct {
                            const data = info.field_attrs[idx].defaultValue(FieldType).?;
                        };
                        break :blk &static.data;
                    } else &@field(args, info.field_names[idx]),
                    else => comptime unreachable,
                };
                words[wi] = @intFromPtr(slice.ptr);
                words[wi + 1] = slice.len;
                wi += 2;
            },
            .u64_val => {
                words[wi] = @intCast(@field(args, info.field_names[idx]));
                wi += 1;
            },
            .i64_val => {
                const signed: i64 = @intCast(@field(args, info.field_names[idx]));
                words[wi] = @bitCast(signed);
                wi += 1;
            },
            .u8_val => {
                words[wi] = @intCast(@field(args, info.field_names[idx]));
                wi += 1;
            },
            .custom_fmt => {
                const Thunk = struct {
                    fn call(ptr: *const anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                        const val: *const FieldType = @ptrCast(@alignCast(ptr));
                        return val.*.format(writer);
                    }
                };
                const val_ptr: *const FieldType = if (info.field_attrs[idx].@"comptime") blk: {
                    const static = struct {
                        const data = info.field_attrs[idx].defaultValue(FieldType).?;
                    };
                    break :blk &static.data;
                } else &@field(args, info.field_names[idx]);
                const fn_ptr: CustomFormatFn = &Thunk.call;
                words[wi] = @intFromPtr(fn_ptr);
                words[wi + 1] = @intFromPtr(val_ptr);
                wi += 2;
            },
        }
    }
    return dispatchFormat(mode, target, compiled.tmpl, &words);
}

inline fn dispatchFormat(comptime mode: InvokeMode, target: anytype, tmpl: [*:0]const u8, words: [*]const u64) invokeReturnType(mode) {
    return switch (mode) {
        .writer => formatInto(target, tmpl, words),
        .alloc => allocFormat(target, tmpl, words),
        .buf => bufFormat(target, tmpl, words),
    };
}

fn compileOrError(comptime fmt: []const u8, comptime ArgsType: type) CompiledTemplate {
    return switch (comptime compileTemplate(fmt, ArgsType)) {
        .ok => |c| c,
        .err => |msg| @compileError(msg),
    };
}

noinline fn allocFormat(alloc: Allocator, tmpl: [*:0]const u8, words: [*]const u64) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    formatInto(&out.writer, tmpl, words) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

noinline fn bufFormat(buf: []u8, tmpl: [*:0]const u8, words: [*]const u64) BufPrintError![]u8 {
    var writer: std.Io.Writer = .fixed(buf);
    formatInto(&writer, tmpl, words) catch return error.NoSpaceLeft;
    return writer.buffered();
}

noinline fn formatInto(writer: *std.Io.Writer, tmpl: [*:0]const u8, words: [*]const u64) std.Io.Writer.Error!void {
    var i: usize = 0;
    var wi: usize = 0;
    while (tmpl[i] != 0) {
        const lit_start = i;
        while (tmpl[i] != 0 and tmpl[i] != op_esc) : (i += 1) {}
        if (i > lit_start) try writer.writeAll(tmpl[lit_start..i]);
        if (tmpl[i] == 0) break;

        i += 1;
        const op = tmpl[i];
        i += 1;
        switch (op) {
            op_soh => try writer.writeByte(op_esc),
            op_nul => try writer.writeByte(0),
            op_padded => {
                const base_op = tmpl[i];
                const flags = tmpl[i + 1];
                const fill_encoded = tmpl[i + 2];
                const width = tmpl[i + 3];
                i += 4;
                try emitOp(writer, base_op, decodePaddedOptions(flags, fill_encoded, width), words, &wi);
            },
            else => try emitOp(writer, op, .{}, words, &wi),
        }
    }
}

fn decodePaddedOptions(flags: u8, fill_encoded: u8, width: u8) std.fmt.Options {
    const alignment: std.fmt.Alignment = switch (flags & 0x03) {
        0 => .left,
        1 => .center,
        else => .right,
    };
    const fill: u8 = if ((flags & flag_zero_fill) != 0) 0 else fill_encoded;
    return .{
        .fill = fill,
        .alignment = alignment,
        .width = width,
        .precision = null,
    };
}

fn writeHexMag(buf: *[24]u8, value: u64, upper: bool) []const u8 {
    const digits = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    var n = value;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = digits[@as(usize, @intCast(n & 0x0f))];
        n >>= 4;
        if (n == 0) break;
    }
    return buf[i..];
}

fn emitOp(
    writer: *std.Io.Writer,
    op: u8,
    options: std.fmt.Options,
    words: [*]const u64,
    wi: *usize,
) std.Io.Writer.Error!void {
    switch (op) {
        op_str => {
            const slice = readSlice(words, wi);
            if (options.width == null) return writer.writeAll(slice);
            try writer.alignBufferOptions(slice, options);
        },
        op_u64_dec => {
            const val = words[wi.*];
            wi.* += 1;
            try writer.printInt(val, 10, .lower, options);
        },
        op_i64_dec => {
            const val: i64 = @bitCast(words[wi.*]);
            wi.* += 1;
            try writer.printInt(val, 10, .lower, options);
        },
        op_u64_hex_lo, op_u64_hex_hi => {
            var buf: [24]u8 = undefined;
            const val = words[wi.*];
            wi.* += 1;
            const digits = writeHexMag(&buf, val, op == op_u64_hex_hi);
            if (options.width == null) return writer.writeAll(digits);
            try writer.alignBufferOptions(digits, options);
        },
        op_i64_hex_lo, op_i64_hex_hi => {
            var buf: [24]u8 = undefined;
            const val: i64 = @bitCast(words[wi.*]);
            wi.* += 1;
            const neg = val < 0;
            const mag: u64 = if (neg) @intCast(-@as(i128, val)) else @intCast(val);
            const digits = writeHexMag(&buf, mag, op == op_i64_hex_hi);
            const slice = if (!neg and options.width == null) digits else blk: {
                const start_idx = buf.len - digits.len - 1;
                buf[start_idx] = if (neg) '-' else '+';
                break :blk buf[start_idx..];
            };
            if (options.width == null) return writer.writeAll(slice);
            try writer.alignBufferOptions(slice, options);
        },
        op_hex_bytes_lo, op_hex_bytes_hi => {
            const slice = readSlice(words, wi);
            try writer.printHex(slice, if (op == op_hex_bytes_hi) .upper else .lower);
        },
        op_char => {
            const byte: u8 = @intCast(words[wi.*]);
            wi.* += 1;
            if (options.width == null) return writer.writeByte(byte);
            try writer.alignBufferOptions(&.{byte}, options);
        },
        op_custom => {
            const fn_ptr: CustomFormatFn = @ptrFromInt(@as(usize, @intCast(words[wi.*])));
            const ctx_ptr: *const anyopaque = @ptrFromInt(@as(usize, @intCast(words[wi.* + 1])));
            wi.* += 2;
            try fn_ptr(ctx_ptr, writer);
        },
        else => unreachable,
    }
}

fn readSlice(words: [*]const u64, wi: *usize) []const u8 {
    const ptr_word = words[wi.*];
    const len_word = words[wi.* + 1];
    wi.* += 2;
    const len: usize = @intCast(len_word);
    if (len == 0) return "";
    const ptr: [*]const u8 = @ptrFromInt(@as(usize, @intCast(ptr_word)));
    return ptr[0..len];
}

fn isByteSliceType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            .many => p.child == u8 and p.sentinel() == @as(u8, 0),
            else => false,
        },
        .array => |a| a.child == u8,
        else => false,
    };
}

fn classifyIntArg(
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
    comptime unsigned_op: u8,
    comptime signed_op: u8,
) SpecResult {
    return switch (@typeInfo(FieldType)) {
        .int => |info| blk: {
            if (info.bits > 64) break :blk .{ .err = "fmt_rt: integers wider than 64 bits are not supported" };
            if (info.signedness == .unsigned) {
                break :blk .{ .ok = .{ .op = unsigned_op, .kind = .u64_val, .words = 1 } };
            }
            break :blk .{ .ok = .{ .op = signed_op, .kind = .i64_val, .words = 1 } };
        },
        .comptime_int => blk: {
            const val = attrs.defaultValue(comptime_int).?;
            if (val >= 0 and val <= std.math.maxInt(u64)) {
                break :blk .{ .ok = .{ .op = unsigned_op, .kind = .u64_val, .words = 1 } };
            }
            if (val < 0 and val >= std.math.minInt(i64)) {
                break :blk .{ .ok = .{ .op = signed_op, .kind = .i64_val, .words = 1 } };
            }
            break :blk .{ .err = "fmt_rt: comptime_int out of 64-bit range" };
        },
        else => .{ .err = "fmt_rt: expected integer argument" },
    };
}

fn classifyCharArg(comptime FieldType: type, comptime attrs: std.lang.Type.Struct.FieldAttributes) SpecResult {
    return switch (@typeInfo(FieldType)) {
        .int => |info| blk: {
            if (info.signedness != .unsigned or info.bits > 8) {
                break :blk .{ .err = "fmt_rt: {c} requires unsigned integer <= 8 bits" };
            }
            break :blk .{ .ok = .{ .op = op_char, .kind = .u8_val, .words = 1 } };
        },
        .comptime_int => blk: {
            const val = attrs.defaultValue(comptime_int).?;
            if (val < 0 or val > 255) break :blk .{ .err = "fmt_rt: {c} comptime_int must be in 0..255" };
            break :blk .{ .ok = .{ .op = op_char, .kind = .u8_val, .words = 1 } };
        },
        else => .{ .err = "fmt_rt: {c} requires u8 argument" },
    };
}

fn classifyCustomFmtArg(comptime ph: ParsedPlaceholder, comptime FieldType: type) SpecResult {
    if (ph.width != null or ph.alignment != .right or ph.fill != ' ') {
        return .{ .err = "fmt_rt: format options are forbidden on {f}" };
    }
    const has_format = switch (@typeInfo(FieldType)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(FieldType, "format"),
        .pointer => |p| p.size == .one and switch (@typeInfo(p.child)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(p.child, "format"),
            else => false,
        },
        else => false,
    };
    if (!has_format) return .{ .err = "fmt_rt: {f} requires a type with a format method" };
    return .{ .ok = .{ .op = op_custom, .kind = .custom_fmt, .words = 2 } };
}

fn classifySpec(
    comptime ph: ParsedPlaceholder,
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
) SpecResult {
    if (ph.spec.len != 1) return .{ .err = "fmt_rt: unsupported format specifier" };
    return switch (ph.spec[0]) {
        's' => if (isByteSliceType(FieldType))
            .{ .ok = .{ .op = op_str, .kind = .slice, .words = 2 } }
        else
            .{ .err = "fmt_rt: {s} requires a byte slice or u8 array" },
        'd' => classifyIntArg(FieldType, attrs, op_u64_dec, op_i64_dec),
        'x' => classifyHexArg(ph, FieldType, attrs, op_u64_hex_lo, op_i64_hex_lo, op_hex_bytes_lo),
        'X' => classifyHexArg(ph, FieldType, attrs, op_u64_hex_hi, op_i64_hex_hi, op_hex_bytes_hi),
        'c' => classifyCharArg(FieldType, attrs),
        'f' => classifyCustomFmtArg(ph, FieldType),
        else => .{ .err = "fmt_rt: unsupported format specifier" },
    };
}

fn classifyHexArg(
    comptime ph: ParsedPlaceholder,
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
    comptime u_op: u8,
    comptime i_op: u8,
    comptime bytes_op: u8,
) SpecResult {
    if (isByteSliceType(FieldType)) {
        if (ph.width != null or ph.alignment != .right or ph.fill != ' ') {
            return .{ .err = "fmt_rt: format options are forbidden on byte-slice {x}/{X}" };
        }
        return .{ .ok = .{ .op = bytes_op, .kind = .slice, .words = 2 } };
    }
    return classifyIntArg(FieldType, attrs, u_op, i_op);
}

fn parsePlaceholder(comptime body: []const u8) PlaceholderResult {
    if (body.len == 0) return .{ .err = "fmt_rt: empty {} specifier is not supported" };
    if (body[0] == '[' or (body[0] >= '0' and body[0] <= '9')) {
        return .{ .err = "fmt_rt: positional and named arguments are not supported" };
    }

    const colon = std.mem.findScalar(u8, body, ':');
    const spec = if (colon) |c| body[0..c] else body;
    if (spec.len != 1) return .{ .err = "fmt_rt: unsupported format specifier" };
    if (colon == null) {
        return .{ .ok = .{ .spec = spec, .fill = ' ', .alignment = .right, .width = null } };
    }

    const opts = body[colon.? + 1 ..];
    var p: usize = 0;
    var fill: ?u8 = null;
    if (p + 1 < opts.len and (opts[p + 1] == '<' or opts[p + 1] == '^' or opts[p + 1] == '>')) {
        fill = opts[p];
        p += 1;
    }

    var alignment: ?std.fmt.Alignment = null;
    if (p < opts.len) {
        alignment = switch (opts[p]) {
            '<' => .left,
            '^' => .center,
            '>' => .right,
            else => null,
        };
        if (alignment != null) p += 1;
    }

    if (fill == null and alignment == null and p < opts.len and opts[p] == '0') {
        fill = '0';
    }

    var width: ?usize = null;
    while (p < opts.len and opts[p] >= '0' and opts[p] <= '9') : (p += 1) {
        const digit: usize = opts[p] - '0';
        const next = (width orelse 0) * 10 + digit;
        if (next > max_width) return .{ .err = "fmt_rt: format width exceeds 255" };
        width = next;
    }

    if (p < opts.len) {
        if (opts[p] == '.') return .{ .err = "fmt_rt: precision specifiers are not supported" };
        if (opts[p] == '[') return .{ .err = "fmt_rt: dynamic width is not supported" };
        return .{ .err = "fmt_rt: invalid format options" };
    }

    return .{ .ok = .{
        .spec = spec,
        .fill = fill orelse ' ',
        .alignment = alignment orelse .right,
        .width = if (width) |w| @intCast(w) else null,
    } };
}

fn encodeFlags(comptime alignment: std.fmt.Alignment, comptime fill: u8) u8 {
    const align_bits: u8 = switch (alignment) {
        .left => 0,
        .center => 1,
        .right => 2,
    };
    return flag_base | align_bits | (if (fill == 0) flag_zero_fill else 0);
}

fn compileTemplate(comptime fmt: []const u8, comptime ArgsType: type) CompileResult {
    @setEvalBranchQuota(20_000);
    const ti = @typeInfo(ArgsType);
    if (ti != .@"struct" or !ti.@"struct".is_tuple) {
        return .{ .err = "fmt_rt: args must be a tuple" };
    }
    const field_types = ti.@"struct".field_types;
    const field_attrs = ti.@"struct".field_attrs;
    if (field_types.len > max_args) return .{ .err = "fmt_rt: too many format arguments" };

    var buf: [fmt.len * 5 + 8]u8 = undefined;
    var out_len: usize = 0;
    var kinds: [max_args]ArgKind = undefined;
    var arg_idx: usize = 0;
    var word_count: usize = 0;

    var i: usize = 0;
    while (i < fmt.len) {
        const b = fmt[i];
        if (b == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                buf[out_len] = '{';
                out_len += 1;
                i += 2;
                continue;
            }
            const end = std.mem.findScalarPos(u8, fmt, i + 1, '}') orelse {
                return .{ .err = "fmt_rt: unclosed '{' in format string" };
            };
            const ph = switch (parsePlaceholder(fmt[i + 1 .. end])) {
                .ok => |p| p,
                .err => |msg| return .{ .err = msg },
            };
            if (arg_idx >= field_types.len) return .{ .err = "fmt_rt: too few arguments for format string" };
            const spec = switch (classifySpec(ph, field_types[arg_idx], field_attrs[arg_idx])) {
                .ok => |s| s,
                .err => |msg| return .{ .err = msg },
            };
            kinds[arg_idx] = spec.kind;
            arg_idx += 1;
            word_count += spec.words;

            buf[out_len] = op_esc;
            out_len += 1;
            if (ph.width != null and ph.width.? > 0) {
                buf[out_len] = op_padded;
                buf[out_len + 1] = spec.op;
                buf[out_len + 2] = encodeFlags(ph.alignment, ph.fill);
                buf[out_len + 3] = if (ph.fill == 0) 0x01 else ph.fill;
                buf[out_len + 4] = ph.width.?;
                out_len += 5;
            } else {
                buf[out_len] = spec.op;
                out_len += 1;
            }
            i = end + 1;
            continue;
        }
        if (b == '}') {
            if (i + 1 < fmt.len and fmt[i + 1] == '}') {
                buf[out_len] = '}';
                out_len += 1;
                i += 2;
                continue;
            }
            return .{ .err = "fmt_rt: unmatched '}' in format string" };
        }
        if (b == op_esc) {
            buf[out_len] = op_esc;
            buf[out_len + 1] = op_soh;
            out_len += 2;
        } else if (b == 0) {
            buf[out_len] = op_esc;
            buf[out_len + 1] = op_nul;
            out_len += 2;
        } else {
            buf[out_len] = b;
            out_len += 1;
        }
        i += 1;
    }

    if (arg_idx != field_types.len) return .{ .err = "fmt_rt: unused arguments in format string" };

    buf[out_len] = 0;
    const final_len = out_len;
    const final_bytes: [final_len:0]u8 = buf[0..final_len :0].*;
    const static = struct {
        const bytes: [final_len:0]u8 = final_bytes;
    };
    return .{ .ok = .{
        .tmpl = &static.bytes,
        .kinds = kinds,
        .arg_count = arg_idx,
        .word_count = word_count,
    } };
}

fn expectMatchesStd(comptime fmt: []const u8, args: anytype) !void {
    const alloc = std.testing.allocator;

    const expected = try alloc.print(fmt, args);
    defer alloc.free(expected);

    // 1. allocPrint
    const got_alloc = try allocPrint(alloc, fmt, args);
    defer alloc.free(got_alloc);
    try std.testing.expectEqualStrings(expected, got_alloc);

    // 2. print into *std.Io.Writer
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try print(&aw.writer, fmt, args);
    try std.testing.expectEqualStrings(expected, aw.writer.buffered());

    // 3. bufPrint (exact-fit and generous buffer)
    const exact_buf = try alloc.alloc(u8, expected.len);
    defer alloc.free(exact_buf);
    const got_exact = try bufPrint(exact_buf, fmt, args);
    try std.testing.expectEqualStrings(expected, got_exact);

    if (expected.len > 0) {
        const short_buf = try alloc.alloc(u8, expected.len - 1);
        defer alloc.free(short_buf);
        try std.testing.expectError(error.NoSpaceLeft, bufPrint(short_buf, fmt, args));
    }
}

fn expectRejected(comptime fmt: []const u8, comptime ArgsType: type) !void {
    const res = comptime compileTemplate(fmt, ArgsType);
    try std.testing.expect(res == .err);
}

test "fmt_rt matches std.fmt on literals, escapes, control bytes, and UTF-8" {
    try expectMatchesStd("", .{});
    try expectMatchesStd("plain text", .{});
    try expectMatchesStd("line1\nline2\r\n\tindented", .{});
    try expectMatchesStd("{{braces}} {{s}} {{{{}}}}", .{});
    try expectMatchesStd("UTF-8: ✓ ✗ · — café 日本語", .{});
    try expectMatchesStd("esc:\x01 nul:\x00 tail", .{});
    try expectMatchesStd("ansi:\x1b[31mred\x1b[0m", .{});
}

test "fmt_rt matches std.fmt on {s} strings, empty strings, arrays, padding, alignment, and UTF-8" {
    const empty: []const u8 = "";
    const utf8: []const u8 = "café ✓";
    const with_nul: []const u8 = "a\x00\x01b";
    var mut_arr = [4]u8{ 'w', 'o', 'r', 'd' };
    const const_arr = [3]u8{ 'a', 'b', 'c' };
    const sentinel_slice: [:0]const u8 = "zstr";
    const sentinel_ptr: [*:0]const u8 = sentinel_slice.ptr;

    try expectMatchesStd("{s}", .{empty});
    try expectMatchesStd("[{s}]", .{"hello"});
    try expectMatchesStd("{s}", .{utf8});
    try expectMatchesStd("{s}", .{with_nul});
    try expectMatchesStd("{s}|{s}|{s}|{s}|{s}", .{ &mut_arr, mut_arr, const_arr, sentinel_slice, sentinel_ptr });

    // Padding, alignment, width <= len, width == 0, odd center split, UTF-8 byte-length padding.
    try expectMatchesStd("{s:6}", .{"hi"});
    try expectMatchesStd("{s:<6}", .{"hi"});
    try expectMatchesStd("{s:>6}", .{"hi"});
    try expectMatchesStd("{s:^6}", .{"hi"});
    try expectMatchesStd("{s:^7}", .{"hi"});
    try expectMatchesStd("{s:.<6}", .{"hi"});
    try expectMatchesStd("{s:*>6}", .{"hi"});
    try expectMatchesStd("{s:*^5}", .{"a"});
    try expectMatchesStd("{s:0>4}", .{empty});
    try expectMatchesStd("{s:2}", .{"abcdef"});
    try expectMatchesStd("{s:0}", .{"abc"});
    try expectMatchesStd("{s:10}", .{utf8});
    try expectMatchesStd("{s:\x00>5}", .{"hi"});
}

test "fmt_rt matches std.fmt on {d} signed, unsigned, negative, large ints, and padding" {
    const u0_v: u8 = 0;
    const u8_max: u8 = std.math.maxInt(u8);
    const u16_max: u16 = std.math.maxInt(u16);
    const u32_max: u32 = std.math.maxInt(u32);
    const u64_max: u64 = std.math.maxInt(u64);
    const usize_v: usize = 123_456_789;

    const i8_min: i8 = std.math.minInt(i8);
    const i32_neg: i32 = -42;
    const i32_pos: i32 = 5;
    const i32_zero: i32 = 0;
    const i64_min: i64 = std.math.minInt(i64);
    const i64_max: i64 = std.math.maxInt(i64);
    const isize_neg: isize = -9999;

    try expectMatchesStd("{d} {d} {d} {d} {d} {d}", .{ u0_v, u8_max, u16_max, u32_max, u64_max, usize_v });
    try expectMatchesStd("{d} {d} {d} {d} {d} {d} {d}", .{ i8_min, i32_neg, i32_pos, i32_zero, i64_min, i64_max, isize_neg });
    try expectMatchesStd("{d} {d} {d}", .{ 0, 18_446_744_073_709_551_615, -9_223_372_036_854_775_808 });

    // Padded unsigned, comptime_int, positive signed (+), and negative signed (-).
    try expectMatchesStd("{d:0>2} {d:0>4} {d:04} {d:0>20}", .{ @as(u8, 7), @as(u32, 42), @as(u32, 42), u64_max });
    try expectMatchesStd("{d:0>4} {d:0>4} {d:0>4}", .{ 5, i32_pos, i32_neg });
    try expectMatchesStd("{d:<6} {d:>6} {d:^6} {d:^7} {d:_<5}", .{ i32_neg, i32_pos, i32_neg, i32_pos, @as(u32, 9) });
    try expectMatchesStd("{d:0>0} {d:0>0}", .{ i32_pos, i32_neg });
    try expectMatchesStd("{d:0>25}", .{i64_min});
}

test "fmt_rt matches std.fmt on {x}, {X}, hex byte slices, and {c}" {
    const u64_max: u64 = std.math.maxInt(u64);
    const i64_min: i64 = std.math.minInt(i64);
    const i32_neg: i32 = -255;
    const i32_pos: i32 = 15;
    const digest = [4]u8{ 0x00, 0x0a, 0xbe, 0xff };
    const empty_bytes: []const u8 = "";

    try expectMatchesStd("{x} {X} {x:0>2} {X:0>2} {x:0>16} {X:0>16}", .{
        @as(u32, 0xdeadbeef),
        @as(u32, 0xdeadbeef),
        @as(u8, 0x0a),
        @as(u8, 0x0a),
        u64_max,
        u64_max,
    });
    try expectMatchesStd("{x} {X} {x:0>6} {X:_<6} {x:^7} {x}", .{
        i32_neg,
        i32_neg,
        i32_neg,
        i32_pos,
        i32_pos,
        i64_min,
    });
    try expectMatchesStd("{x} {X} {x} {X}", .{ 0xab, 0xab, -0xab, -0xab });
    try expectMatchesStd("{x}|{X}|{x}|{X}|{x}", .{ &digest, &digest, digest, empty_bytes, @as([]const u8, &digest) });

    // {c} ASCII, control, high bytes, and padded alignment.
    try expectMatchesStd("{c}{c}{c}{c}", .{ @as(u8, 'A'), @as(u8, 0), @as(u8, 1), @as(u8, 0xff) });
    try expectMatchesStd("{c} {c:4} {c:<4} {c:>4} {c:^5} {c:*>3}", .{ 'Z', @as(u8, 'x'), @as(u8, 'x'), @as(u8, 'x'), @as(u8, 'x'), @as(u8, 'x') });
}

noinline fn testMakeRuntimeArray(seed: u8) [4]u8 {
    return .{ seed, seed + 1, seed + 2, seed + 3 };
}

test "fmt_rt keeps by-value function-result arrays alive across formatting" {
    const alloc = std.testing.allocator;
    var seed_a: u8 = 'a';
    var seed_b: u8 = 'w';
    var seed_hex: u8 = 0x1a;
    _ = .{ &seed_a, &seed_b, &seed_hex };
    const const_arr = [3]u8{ 'X', 'Y', 'Z' };

    const expected = "abcd|wxyz|1a1b1c1d|XYZ|42";

    const got_alloc = try allocPrint(alloc, "{s}|{s}|{x}|{s}|{d}", .{
        testMakeRuntimeArray(seed_a),
        testMakeRuntimeArray(seed_b),
        testMakeRuntimeArray(seed_hex),
        const_arr,
        42,
    });
    defer alloc.free(got_alloc);
    try std.testing.expectEqualStrings(expected, got_alloc);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try print(&aw.writer, "{s}|{s}|{x}|{s}|{d}", .{
        testMakeRuntimeArray(seed_a),
        testMakeRuntimeArray(seed_b),
        testMakeRuntimeArray(seed_hex),
        const_arr,
        42,
    });
    try std.testing.expectEqualStrings(expected, aw.writer.buffered());

    var buf: [64]u8 = undefined;
    const got_buf = try bufPrint(&buf, "{s}|{s}|{x}|{s}|{d}", .{
        testMakeRuntimeArray(seed_a),
        testMakeRuntimeArray(seed_b),
        testMakeRuntimeArray(seed_hex),
        const_arr,
        42,
    });
    try std.testing.expectEqualStrings(expected, got_buf);
}

test "fmt_rt matches std.fmt on mixed multi-arg templates up to max_args" {
    try expectMatchesStd(
        "{s}={d} {x:0>4} {X:0>2} {c} {s:<5} {d:0>3} {d} {s} {d} {x} {c} {s} {d} {s} {d} {s} {d} {s} {d} {s} {d} {s} {d}",
        .{
            "k",        @as(i32, -7), @as(u16, 0x2a), @as(u8, 0x0f), '!',            "ok",
            @as(u8, 3), @as(u64, 99), "",             @as(i64, -1),  @as(u32, 0x10), '@',
            "a",        1,            "b",            2,             "c",            3,
            "d",        4,            "e",            5,             "f",            6,
        },
    );
}

test "fmt_rt propagates allocation failure and fixed-writer overflow" {
    try std.testing.expectError(error.OutOfMemory, allocPrint(std.testing.failing_allocator, "hello {s} {d}", .{ "world", @as(u32, 42) }));

    var tiny: [4]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tiny);
    try std.testing.expectError(error.WriteFailed, print(&w, "hello {d}", .{@as(u32, 1)}));
}

test "fmt_rt rejects unsupported specifiers, types, options, and malformed templates at comptime" {
    const Dummy = struct {
        x: u32 = 0,
        pub fn format(_: @This(), writer: *std.Io.Writer) !void {
            try writer.writeAll("dummy");
        }
    };
    const Color = enum { red };

    // Unsupported specifiers.
    try expectRejected("{}", @TypeOf(.{@as(u32, 1)}));
    try expectRejected("{f}", @TypeOf(.{@as(u32, 1)}));
    try expectRejected("{f:>8}", @TypeOf(.{Dummy{}}));
    try expectRejected("{any}", @TypeOf(.{@as(u32, 1)}));
    try expectRejected("{u}", @TypeOf(.{@as(u21, 'A')}));
    try expectRejected("{b}", @TypeOf(.{@as(u32, 5)}));
    try expectRejected("{o}", @TypeOf(.{@as(u32, 5)}));
    try expectRejected("{e}", @TypeOf(.{@as(f64, 1.5)}));
    try expectRejected("{E}", @TypeOf(.{@as(f64, 1.5)}));
    try expectRejected("{t}", @TypeOf(.{Color.red}));
    try expectRejected("{q}", @TypeOf(.{"hi"}));
    try expectRejected("{*}", @TypeOf(.{@as(*const u8, &"a"[0])}));
    try expectRejected("{B}", @TypeOf(.{@as(u64, 1024)}));
    try expectRejected("{?}", @TypeOf(.{@as(?u32, 1)}));
    try expectRejected("{?d}", @TypeOf(.{@as(?u32, 1)}));
    try expectRejected("{b64}", @TypeOf(.{"abc"}));

    // Unsupported options: precision, positional, named, dynamic width, width > 255.
    try expectRejected("{d:.2}", @TypeOf(.{@as(f64, 1.5)}));
    try expectRejected("{s:.3}", @TypeOf(.{"hello"}));
    try expectRejected("{0s}", @TypeOf(.{"hello"}));
    try expectRejected("{[name]s}", @TypeOf(.{ .name = "hello" }));
    try expectRejected("{s:[w]}", @TypeOf(.{ "hi", @as(usize, 4) }));
    try expectRejected("{d:0>256}", @TypeOf(.{@as(u32, 1)}));
    try expectRejected("{d:foo}", @TypeOf(.{@as(u32, 1)}));

    // Type mismatches and forbidden byte-slice hex options.
    try expectRejected("{s}", @TypeOf(.{@as(u32, 1)}));
    try expectRejected("{d}", @TypeOf(.{"abc"}));
    try expectRejected("{d}", @TypeOf(.{@as(f64, 1.5)}));
    try expectRejected("{d}", @TypeOf(.{Color.red}));
    try expectRejected("{d}", @TypeOf(.{@as(u128, 1)}));
    try expectRejected("{d}", @TypeOf(.{@as(i128, -1)}));
    try expectRejected("{x}", @TypeOf(.{@as(f64, 1.5)}));
    try expectRejected("{x:0>4}", @TypeOf(.{"ab"}));
    try expectRejected("{X:4}", @TypeOf(.{[2]u8{ 1, 2 }}));
    try expectRejected("{c}", @TypeOf(.{@as(u16, 65)}));
    try expectRejected("{c}", @TypeOf(.{@as(i8, 65)}));
    try expectRejected("{c}", @TypeOf(.{256}));
    try expectRejected("{c}", @TypeOf(.{-1}));

    // Structural errors: non-tuple, arity mismatch, unmatched braces.
    try expectRejected("{d}", @TypeOf(.{ .n = @as(u32, 1) }));
    try expectRejected("{s} {d}", @TypeOf(.{"only one"}));
    try expectRejected("{s}", @TypeOf(.{ "one", "two" }));
    try expectRejected("{s", @TypeOf(.{"unclosed"}));
    try expectRejected("bad}", @TypeOf(.{}));
}

fn expectPairMatchesStd(comptime fmt: []const u8, args: anytype) !void {
    var std_buf: [256]u8 = undefined;
    var rt_buf: [256]u8 = undefined;
    var w_std: std.Io.Writer = .fixed(&std_buf);
    var w_rt: std.Io.Writer = .fixed(&rt_buf);
    try w_std.print(fmt, args);
    try print(&w_rt, fmt, args);
    try std.testing.expectEqualStrings(w_std.buffered(), w_rt.buffered());
}

test "fmt_rt matches std.Io.Writer.print across randomized values and option combinations" {
    var prng = std.Random.DefaultPrng.init(0xf472_0001);
    const r = prng.random();

    const u64_edges = [_]u64{
        0,
        1,
        0x9,
        0xa,
        0xf,
        0x10,
        0xff,
        0xdead_beef,
        std.math.maxInt(u32),
        std.math.maxInt(u64) - 1,
        std.math.maxInt(u64),
    };
    const i64_edges = [_]i64{
        std.math.minInt(i64),
        std.math.minInt(i64) + 1,
        -0x1_0000_0000,
        -255,
        -16,
        -15,
        -1,
        0,
        1,
        15,
        16,
        255,
        0x1_0000_0000,
        std.math.maxInt(i64) - 1,
        std.math.maxInt(i64),
    };

    const hex_fmts = .{
        "{x}",        "{X}",        "{d}",
        "{x:0}",      "{X:0}",      "{d:0}",
        "{x:1}",      "{X:1}",      "{d:1}",
        "{x:0>1}",    "{X:0>1}",    "{d:0>1}",
        "{x:0>4}",    "{X:0>4}",    "{d:0>4}",
        "{x:0>16}",   "{X:0>16}",   "{d:0>20}",
        "{x:<8}",     "{X:<8}",     "{d:<8}",
        "{x:^9}",     "{X:^9}",     "{d:^9}",
        "{x:>8}",     "{X:>8}",     "{d:>8}",
        "{x:_<10}",   "{X:_^11}",   "{x:->12}",
        "{x:\x00>8}", "{X:\x00<8}", "{d:\x00^9}",
        "{x:0>24}",   "{X:0>24}",   "{d:0>24}",
    };

    inline for (hex_fmts) |fmt| {
        for (u64_edges) |v| try expectPairMatchesStd(fmt, .{v});
        for (i64_edges) |v| try expectPairMatchesStd(fmt, .{v});
        for (0..128) |_| {
            try expectPairMatchesStd(fmt, .{r.int(u64)});
            try expectPairMatchesStd(fmt, .{r.int(i64)});
        }
    }

    const str_fmts = .{
        "{s}",        "{s:0}",        "{s:1}",      "{s:<8}",
        "{s:^9}",     "{s:>8}",       "{s:_<12}",   "{s:0>10}",
        "{s:\x00>8}", "{s:<28}{s}\n", "{s}: {s}\n",
    };
    const sample_strs = [_][]const u8{
        "",
        "a",
        "hello",
        "0123456789abcdef0123456789abcdef",
        "ctrl\x00\x01\x1b\n\t",
        "utf8 日本語 🚀",
        "bad\x80\xfe\xff",
    };
    inline for (str_fmts) |fmt| {
        if (comptime std.mem.count(u8, fmt, "{s") == 1) {
            for (sample_strs) |s| try expectPairMatchesStd(fmt, .{s});
            for (0..64) |_| {
                var raw: [32]u8 = undefined;
                const n = r.uintLessThan(usize, raw.len + 1);
                r.bytes(raw[0..n]);
                try expectPairMatchesStd(fmt, .{raw[0..n]});
            }
        } else {
            for (sample_strs) |a| {
                for (sample_strs) |b| try expectPairMatchesStd(fmt, .{ a, b });
            }
        }
    }

    const char_fmts = .{ "{c}", "{c:0}", "{c:1}", "{c:<4}", "{c:^5}", "{c:>4}", "{c:_>6}", "{c:\x00<4}" };
    inline for (char_fmts) |fmt| {
        for (0..256) |b| try expectPairMatchesStd(fmt, .{@as(u8, @intCast(b))});
    }
}

test "fmt_rt supports {f} custom formatters by value and pointer" {
    const Custom = struct {
        label: []const u8,
        n: u32,
        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.writeAll(self.label);
            try writer.writeByte('#');
            try writer.printInt(self.n, 10, .lower, .{});
        }
    };
    const item: Custom = .{ .label = "item", .n = 7 };
    try expectPairMatchesStd("val={f} ptr={f} tail={d}", .{ item, &item, @as(u32, 9) });
    try expectPairMatchesStd("comptime={f}", .{Custom{ .label = "ct", .n = 3 }});
}
