//! Pure JSON-RPC 2.0 wire types, frame parser, and encoders for the
//! fx sandbox protocol (`tests/tla/sandbox/SandboxProtocol.tla`).
//!
//! No I/O, no clock (`RULES.md` R1.5). Every byte decoder has a fuzz target (R3.2).
const std = @import("std");
const json_depth = @import("../shared/json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Current fx sandbox protocol version pinned by `initialize`.
pub const protocol_version: u32 = 1;
/// Maximum single JSON-RPC frame size in bytes (1 MiB, R3.7).
pub const max_frame_bytes: usize = 1_048_576;
/// Maximum diagnostic stderr bytes buffered from a provider process.
pub const max_provider_stderr_bytes: usize = 64 * 1024;
/// Recommended maximum bytes per `exec/output` chunk.
pub const max_output_chunk_bytes: usize = 64 * 1024;

pub const ErrorCode = struct {
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    pub const internal_error: i64 = -32603;

    pub const unauthorized: i64 = -32001;
    pub const not_configured: i64 = -32002;
    pub const unsupported_feature: i64 = -32003;
    pub const already_exists: i64 = -32010;
    pub const snapshot_not_found: i64 = -32011;
    pub const sandbox_not_found: i64 = -32012;
    pub const sandbox_stopped: i64 = -32013;
    pub const exec_failed: i64 = -32014;
    pub const kill_failed: i64 = -32015;
    pub const transfer_failed: i64 = -32016;
};

pub const Feature = enum {
    setup,
    snapshot,
    shell,
    extend,

    pub fn fromName(name: []const u8) ?Feature {
        if (std.mem.eql(u8, name, "setup")) return .setup;
        if (std.mem.eql(u8, name, "snapshot")) return .snapshot;
        if (std.mem.eql(u8, name, "shell")) return .shell;
        if (std.mem.eql(u8, name, "extend")) return .extend;
        return null;
    }

    pub fn label(self: Feature) []const u8 {
        return switch (self) {
            .setup => "setup",
            .snapshot => "snapshot",
            .shell => "shell",
            .extend => "extend",
        };
    }
};

pub const FeatureSet = struct {
    setup: bool = false,
    snapshot: bool = false,
    shell: bool = false,
    extend: bool = false,

    pub fn has(self: FeatureSet, f: Feature) bool {
        return switch (f) {
            .setup => self.setup,
            .snapshot => self.snapshot,
            .shell => self.shell,
            .extend => self.extend,
        };
    }

    pub fn add(self: *FeatureSet, f: Feature) void {
        switch (f) {
            .setup => self.setup = true,
            .snapshot => self.snapshot = true,
            .shell => self.shell = true,
            .extend => self.extend = true,
        }
    }
};

pub const RpcError = struct {
    code: i64,
    message: []const u8,
};

pub const OutputStream = enum {
    stdout,
    stderr,
};

pub const ExecOutputNotification = struct {
    id: i64,
    stream: OutputStream,
    data: []const u8,
};

pub const IncomingFrame = union(enum) {
    response_ok: struct {
        id: i64,
        result: std.json.Value,
    },
    response_err: struct {
        id: i64,
        err: RpcError,
    },
    exec_output: ExecOutputNotification,
    other_notification: []const u8,
};

pub const IncomingRequest = struct {
    id: ?i64,
    method: []const u8,
    params: std.json.Value,
};

pub const ParseError = error{
    FrameTooLarge,
    NestingTooDeep,
    InvalidJson,
    InvalidProtocol,
    OutOfMemory,
};

pub fn parseErrorText(err: ParseError) []const u8 {
    return switch (err) {
        error.FrameTooLarge => "frame too large",
        error.NestingTooDeep => "JSON nesting too deep",
        error.InvalidJson => "invalid JSON",
        error.InvalidProtocol => "invalid JSON-RPC frame",
        error.OutOfMemory => "out of memory",
    };
}

pub const InitializeResult = struct {
    protocol_version: u32,
    name: []const u8,
    version: []const u8,
    features: FeatureSet,
};

pub const AuthStatusResult = struct {
    signed_in: bool,
    ready: bool,
    account: ?[]const u8 = null,
    destination: ?[]const u8 = null,
    team: ?[]const u8 = null,
    project: ?[]const u8 = null,
    org_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    login_hint: ?[]const u8 = null,
    setup_hint: ?[]const u8 = null,
    notes: []const []const u8 = &.{},
};

pub const CreateResult = struct {
    sandbox: []const u8,
    workdir: ?[]const u8 = null,
};

pub const ListEntry = struct {
    name: []const u8,
    status: []const u8,
};

pub const ListResult = struct {
    sandboxes: []const ListEntry,
    next_cursor: ?[]const u8 = null,
    truncated: bool = false,
};

pub const RemoveFailure = struct {
    name: []const u8,
    message: []const u8,
};

pub const RemoveResult = struct {
    removed: []const []const u8,
    failed: []const RemoveFailure,
};

pub const SnapshotCreateResult = struct {
    snapshot: []const u8,
    size_bytes: ?u64 = null,
};

pub const ConnectEnvPair = struct {
    key: []const u8,
    value: []const u8,
};

pub const ConnectResult = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: []const ConnectEnvPair = &.{},
};

pub const SetupOption = struct {
    id: []const u8,
    label: []const u8,
    can_create: bool = false,
};

pub const SetupOptionsResult = struct {
    done: bool,
    step: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    options: []const SetupOption = &.{},
};

pub const SetupApplyResult = struct {
    ready: bool,
    destination: []const u8,
    summary: []const u8,
};

/// Parses one newline-stripped JSON-RPC 2.0 frame received from a provider.
/// All returned slices and JSON values live in `arena`.
pub noinline fn parseProviderFrame(arena: Allocator, raw_line: []const u8) ParseError!IncomingFrame {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0) return error.InvalidProtocol;
    if (line.len > max_frame_bytes) return error.FrameTooLarge;
    if (json_depth.exceeds(line)) return error.NestingTooDeep;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const obj = switch (parsed) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };

    const ver = obj.get("jsonrpc") orelse return error.InvalidProtocol;
    switch (ver) {
        .string => |s| if (!std.mem.eql(u8, s, "2.0")) return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    }

    if (obj.get("method")) |method_val| {
        const method = switch (method_val) {
            .string => |s| if (s.len > 0) s else return error.InvalidProtocol,
            else => return error.InvalidProtocol,
        };
        if (std.mem.eql(u8, method, "exec/output")) {
            return .{ .exec_output = try decodeExecOutput(arena, obj.get("params") orelse return error.InvalidProtocol) };
        }
        return .{ .other_notification = method };
    }

    const id_val = obj.get("id") orelse return error.InvalidProtocol;
    const id: i64 = switch (id_val) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };

    const has_result = obj.get("result") != null;
    const has_error = obj.get("error") != null;
    if (has_result == has_error) return error.InvalidProtocol;

    if (obj.get("result")) |res| {
        return .{ .response_ok = .{ .id = id, .result = res } };
    }

    const err_obj = switch (obj.get("error").?) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const code: i64 = switch (err_obj.get("code") orelse return error.InvalidProtocol) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };
    const msg = switch (err_obj.get("message") orelse return error.InvalidProtocol) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    };
    return .{ .response_err = .{ .id = id, .err = .{ .code = code, .message = msg } } };
}

/// Parses one JSON-RPC 2.0 request sent to a server (`fx sandbox provider serve`).
pub noinline fn parseRequestFrame(arena: Allocator, raw_line: []const u8) ParseError!IncomingRequest {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0) return error.InvalidProtocol;
    if (line.len > max_frame_bytes) return error.FrameTooLarge;
    if (json_depth.exceeds(line)) return error.NestingTooDeep;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const obj = switch (parsed) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const ver = obj.get("jsonrpc") orelse return error.InvalidProtocol;
    switch (ver) {
        .string => |s| if (!std.mem.eql(u8, s, "2.0")) return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    }
    const method = switch (obj.get("method") orelse return error.InvalidProtocol) {
        .string => |s| if (s.len > 0) s else return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    };
    const id: ?i64 = if (obj.get("id")) |id_val| switch (id_val) {
        .integer => |n| n,
        .null => null,
        else => return error.InvalidProtocol,
    } else null;
    const params = obj.get("params") orelse std.json.Value{ .null = {} };
    return .{ .id = id, .method = method, .params = params };
}

fn decodeExecOutput(arena: Allocator, val: std.json.Value) ParseError!ExecOutputNotification {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const id: i64 = switch (obj.get("id") orelse return error.InvalidProtocol) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };
    const stream_str = switch (obj.get("stream") orelse return error.InvalidProtocol) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    };
    const stream: OutputStream = if (std.mem.eql(u8, stream_str, "stdout"))
        .stdout
    else if (std.mem.eql(u8, stream_str, "stderr"))
        .stderr
    else
        return error.InvalidProtocol;

    const raw_data = switch (obj.get("data") orelse return error.InvalidProtocol) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    };
    const encoding = if (obj.get("encoding")) |ev| switch (ev) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    } else "utf8";

    if (std.mem.eql(u8, encoding, "utf8")) {
        return .{ .id = id, .stream = stream, .data = raw_data };
    }
    if (std.mem.eql(u8, encoding, "base64")) {
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(raw_data) catch return error.InvalidProtocol;
        if (decoded_len > max_frame_bytes) return error.FrameTooLarge;
        const buf = try arena.alloc(u8, decoded_len);
        std.base64.standard.Decoder.decode(buf, raw_data) catch return error.InvalidProtocol;
        return .{ .id = id, .stream = stream, .data = buf };
    }
    return error.InvalidProtocol;
}

pub noinline fn decodeInitializeResult(val: std.json.Value) ParseError!InitializeResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const ver_i = switch (obj.get("protocolVersion") orelse return error.InvalidProtocol) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };
    if (ver_i < 0 or ver_i > std.math.maxInt(u32)) return error.InvalidProtocol;
    const name = switch (obj.get("name") orelse return error.InvalidProtocol) {
        .string => |s| if (s.len > 0 and s.len <= 128) s else return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    };
    const version = if (obj.get("version")) |vv| switch (vv) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    } else "";

    var features: FeatureSet = .{};
    if (obj.get("features")) |fv| {
        const arr = switch (fv) {
            .array => |a| a,
            else => return error.InvalidProtocol,
        };
        for (arr.items) |item| {
            const fname = switch (item) {
                .string => |s| s,
                else => return error.InvalidProtocol,
            };
            if (Feature.fromName(fname)) |f| features.add(f);
        }
    }
    return .{
        .protocol_version = @intCast(ver_i),
        .name = name,
        .version = version,
        .features = features,
    };
}

pub noinline fn decodeAuthStatusResult(arena: Allocator, val: std.json.Value) ParseError!AuthStatusResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const signed_in = switch (obj.get("signedIn") orelse return error.InvalidProtocol) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    };
    const ready = if (obj.get("ready")) |rv| switch (rv) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    } else signed_in;

    var notes: std.ArrayList([]const u8) = .empty;
    if (obj.get("notes")) |nv| {
        const arr = switch (nv) {
            .array => |a| a,
            .null => null,
            else => return error.InvalidProtocol,
        };
        if (arr) |a| {
            for (a.items) |item| {
                const s = switch (item) {
                    .string => |str| str,
                    else => return error.InvalidProtocol,
                };
                try notes.append(arena, s);
            }
        }
    }

    return .{
        .signed_in = signed_in,
        .ready = ready,
        .account = try optStringField(obj, "account"),
        .destination = try optStringField(obj, "destination"),
        .team = try optStringField(obj, "team"),
        .project = try optStringField(obj, "project"),
        .org_id = try optStringField(obj, "orgId"),
        .project_id = try optStringField(obj, "projectId"),
        .version = try optStringField(obj, "version"),
        .login_hint = try optStringField(obj, "loginHint"),
        .setup_hint = try optStringField(obj, "setupHint"),
        .notes = try notes.toOwnedSlice(arena),
    };
}

pub fn decodeCreateResult(val: std.json.Value) ParseError!CreateResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const sandbox = switch (obj.get("sandbox") orelse return error.InvalidProtocol) {
        .string => |s| if (s.len > 0) s else return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    };
    return .{
        .sandbox = sandbox,
        .workdir = try optStringField(obj, "workdir"),
    };
}

pub fn decodeExecResult(val: std.json.Value) ParseError!u8 {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const code = switch (obj.get("exitCode") orelse return error.InvalidProtocol) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };
    if (code < 0 or code > 255) return error.InvalidProtocol;
    return @intCast(code);
}

pub fn decodeKillResult(val: std.json.Value) ParseError!bool {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    return switch (obj.get("killed") orelse return error.InvalidProtocol) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    };
}

pub fn decodeTransferBytes(val: std.json.Value) ParseError!u64 {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const bytes = switch (obj.get("bytes") orelse return error.InvalidProtocol) {
        .integer => |n| n,
        else => return error.InvalidProtocol,
    };
    if (bytes < 0) return error.InvalidProtocol;
    return @intCast(bytes);
}

pub noinline fn decodeListResult(arena: Allocator, val: std.json.Value) ParseError!ListResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const arr = switch (obj.get("sandboxes") orelse return error.InvalidProtocol) {
        .array => |a| a,
        else => return error.InvalidProtocol,
    };
    var entries: std.ArrayList(ListEntry) = .empty;
    for (arr.items) |item| {
        const eobj = switch (item) {
            .object => |m| m,
            else => return error.InvalidProtocol,
        };
        const name = switch (eobj.get("name") orelse return error.InvalidProtocol) {
            .string => |s| if (s.len > 0) s else return error.InvalidProtocol,
            else => return error.InvalidProtocol,
        };
        const status = switch (eobj.get("status") orelse return error.InvalidProtocol) {
            .string => |s| if (s.len > 0) s else return error.InvalidProtocol,
            else => return error.InvalidProtocol,
        };
        try entries.append(arena, .{ .name = name, .status = status });
    }
    const truncated = if (obj.get("truncated")) |tv| switch (tv) {
        .bool => |b| b,
        .null => false,
        else => return error.InvalidProtocol,
    } else false;
    return .{
        .sandboxes = try entries.toOwnedSlice(arena),
        .next_cursor = try optStringField(obj, "nextCursor"),
        .truncated = truncated,
    };
}

pub noinline fn decodeRemoveResult(arena: Allocator, val: std.json.Value) ParseError!RemoveResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const rem_arr = switch (obj.get("removed") orelse return error.InvalidProtocol) {
        .array => |a| a,
        else => return error.InvalidProtocol,
    };
    var removed: std.ArrayList([]const u8) = .empty;
    for (rem_arr.items) |item| {
        const s = switch (item) {
            .string => |str| str,
            else => return error.InvalidProtocol,
        };
        try removed.append(arena, s);
    }
    var failed: std.ArrayList(RemoveFailure) = .empty;
    if (obj.get("failed")) |fv| {
        const fail_arr = switch (fv) {
            .array => |a| a,
            .null => null,
            else => return error.InvalidProtocol,
        };
        if (fail_arr) |a| {
            for (a.items) |item| {
                const fobj = switch (item) {
                    .object => |m| m,
                    else => return error.InvalidProtocol,
                };
                const name = switch (fobj.get("name") orelse return error.InvalidProtocol) {
                    .string => |s| s,
                    else => return error.InvalidProtocol,
                };
                const message = if (fobj.get("message")) |mv| switch (mv) {
                    .string => |s| s,
                    else => return error.InvalidProtocol,
                } else "remove failed";
                try failed.append(arena, .{ .name = name, .message = message });
            }
        }
    }
    return .{
        .removed = try removed.toOwnedSlice(arena),
        .failed = try failed.toOwnedSlice(arena),
    };
}

fn isSafeWireSnapshotId(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (!std.ascii.isAlphanumeric(s[0])) return false;
    if (std.mem.find(u8, s, "..") != null) return false;
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
        if (!ok) return false;
    }
    return true;
}

pub fn decodeSnapshotCreateResult(val: std.json.Value) ParseError!SnapshotCreateResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const snap = switch (obj.get("snapshot") orelse return error.InvalidProtocol) {
        .string => |s| if (isSafeWireSnapshotId(s)) s else return error.InvalidProtocol,
        else => return error.InvalidProtocol,
    };
    const size_bytes: ?u64 = if (obj.get("sizeBytes")) |sv| switch (sv) {
        .integer => |n| if (n >= 0) @intCast(n) else return error.InvalidProtocol,
        .null => null,
        else => return error.InvalidProtocol,
    } else null;
    return .{ .snapshot = snap, .size_bytes = size_bytes };
}

pub fn decodeSnapshotRemoveResult(val: std.json.Value) ParseError!bool {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    return switch (obj.get("removed") orelse return error.InvalidProtocol) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    };
}

pub noinline fn decodeConnectResult(arena: Allocator, val: std.json.Value) ParseError!ConnectResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const arr = switch (obj.get("argv") orelse return error.InvalidProtocol) {
        .array => |a| a,
        else => return error.InvalidProtocol,
    };
    if (arr.items.len == 0) return error.InvalidProtocol;
    var argv: std.ArrayList([]const u8) = .empty;
    for (arr.items) |item| {
        const s = switch (item) {
            .string => |str| str,
            else => return error.InvalidProtocol,
        };
        try argv.append(arena, s);
    }
    if (argv.items[0].len == 0) return error.InvalidProtocol;

    var env_pairs: std.ArrayList(ConnectEnvPair) = .empty;
    if (obj.get("env")) |ev| {
        switch (ev) {
            .null => {},
            .object => |m| {
                var it = m.iterator();
                while (it.next()) |entry| {
                    const v = switch (entry.value_ptr.*) {
                        .string => |s| s,
                        else => return error.InvalidProtocol,
                    };
                    try env_pairs.append(arena, .{ .key = entry.key_ptr.*, .value = v });
                }
            },
            else => return error.InvalidProtocol,
        }
    }
    return .{
        .argv = try argv.toOwnedSlice(arena),
        .cwd = try optStringField(obj, "cwd"),
        .env = try env_pairs.toOwnedSlice(arena),
    };
}

pub noinline fn decodeSetupOptionsResult(arena: Allocator, val: std.json.Value) ParseError!SetupOptionsResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const done = switch (obj.get("done") orelse return error.InvalidProtocol) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    };
    var options: std.ArrayList(SetupOption) = .empty;
    if (obj.get("options")) |ov| {
        const arr = switch (ov) {
            .array => |a| a,
            .null => null,
            else => return error.InvalidProtocol,
        };
        if (arr) |a| {
            for (a.items) |item| {
                const o = switch (item) {
                    .object => |m| m,
                    else => return error.InvalidProtocol,
                };
                const id = switch (o.get("id") orelse return error.InvalidProtocol) {
                    .string => |s| s,
                    else => return error.InvalidProtocol,
                };
                const lbl = switch (o.get("label") orelse return error.InvalidProtocol) {
                    .string => |s| s,
                    else => return error.InvalidProtocol,
                };
                const can_create = if (o.get("canCreate")) |cv| switch (cv) {
                    .bool => |b| b,
                    .null => false,
                    else => return error.InvalidProtocol,
                } else false;
                try options.append(arena, .{ .id = id, .label = lbl, .can_create = can_create });
            }
        }
    }
    return .{
        .done = done,
        .step = try optStringField(obj, "step"),
        .prompt = try optStringField(obj, "prompt"),
        .options = try options.toOwnedSlice(arena),
    };
}

pub fn decodeSetupApplyResult(val: std.json.Value) ParseError!SetupApplyResult {
    const obj = switch (val) {
        .object => |m| m,
        else => return error.InvalidProtocol,
    };
    const ready = switch (obj.get("ready") orelse return error.InvalidProtocol) {
        .bool => |b| b,
        else => return error.InvalidProtocol,
    };
    const destination = switch (obj.get("destination") orelse return error.InvalidProtocol) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    };
    const summary = switch (obj.get("summary") orelse return error.InvalidProtocol) {
        .string => |s| s,
        else => return error.InvalidProtocol,
    };
    return .{
        .ready = ready,
        .destination = destination,
        .summary = summary,
    };
}

fn optStringField(obj: std.json.ObjectMap, key: []const u8) ParseError!?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        .null => null,
        else => return error.InvalidProtocol,
    };
}

/// Extracts a Vercel snapshot ID (`snap_<alnum>`) from CLI stdout/stderr.
/// Pure bounded scanner safe on arbitrary bytes (`R1.5`, `R3.2`).
pub fn parseSnapshotId(stdout: []const u8, stderr: []const u8) ?[]const u8 {
    return findSnapToken(stderr) orelse findSnapToken(stdout);
}

fn findSnapToken(text: []const u8) ?[]const u8 {
    const prefix = "snap_";
    var pos: usize = 0;
    while (pos < text.len) {
        const idx = std.mem.find(u8, text[pos..], prefix) orelse return null;
        const start = pos + idx;
        var end = start + prefix.len;
        while (end < text.len and (end - start) < 128) : (end += 1) {
            const c = text[end];
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) break;
        }
        if (end > start + prefix.len) return text[start..end];
        pos = start + prefix.len;
    }
    return null;
}

/// Writes a signed integer in base 10 without comptime format-string monomorphization.
pub noinline fn writeI64(w: *std.Io.Writer, n: i64) !void {
    try w.printInt(n, 10, .lower, .{});
}

/// Writes an unsigned integer in base 10 without comptime format-string monomorphization.
pub noinline fn writeU64(w: *std.Io.Writer, n: u64) !void {
    try w.printInt(n, 10, .lower, .{});
}

/// Writes `{"<key>":<json_str>` without inlining JSON escaping into every caller.
pub noinline fn writeFirstJsonStr(w: *std.Io.Writer, key: []const u8, val: []const u8) !void {
    try w.writeAll("{\"");
    try w.writeAll(key);
    try w.writeAll("\":");
    try text_utils.writeJsonCompact(val, w);
}

/// Writes `,"<key>":<json_str>` without inlining JSON escaping into every caller.
pub noinline fn writeJsonStr(w: *std.Io.Writer, key: []const u8, val: []const u8) !void {
    try w.writeAll(",\"");
    try w.writeAll(key);
    try w.writeAll("\":");
    try text_utils.writeJsonCompact(val, w);
}

/// Writes `{"jsonrpc":"2.0","id":<id>,"method":<m>,"params":`.
pub noinline fn writeRequestPrefix(w: *std.Io.Writer, id: i64, method: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeI64(w, id);
    try w.writeAll(",\"method\":");
    try text_utils.writeJsonCompact(method, w);
    try w.writeAll(",\"params\":");
}

/// Writes `{"jsonrpc":"2.0","id":<id>,"result":`.
pub noinline fn writeResultPrefix(w: *std.Io.Writer, id: ?i64) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |n| {
        try writeI64(w, n);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"result\":");
}

/// Writes a JSON-RPC 2.0 error response frame terminated by `\n`.
pub noinline fn writeErrorFrame(w: *std.Io.Writer, id: ?i64, code: i64, message: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |n| {
        try writeI64(w, n);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"error\":{\"code\":");
    try writeI64(w, code);
    try w.writeAll(",\"message\":");
    try text_utils.writeJsonCompact(message, w);
    try w.writeAll("}}\n");
}

test "parseProviderFrame decodes responses, errors, utf8/base64 exec/output, and rejects malformed frames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Initialize response
    const f1 = try parseProviderFrame(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"name\":\"demo\",\"version\":\"1.0\",\"features\":[\"snapshot\",\"shell\",\"future\"]}}\r",
    );
    try std.testing.expect(f1 == .response_ok);
    const init_res = try decodeInitializeResult(f1.response_ok.result);
    try std.testing.expectEqual(@as(u32, 1), init_res.protocol_version);
    try std.testing.expectEqualStrings("demo", init_res.name);
    try std.testing.expect(init_res.features.snapshot);
    try std.testing.expect(init_res.features.shell);
    try std.testing.expect(!init_res.features.setup);

    // Base64 exec/output notification
    const f2 = try parseProviderFrame(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"exec/output\",\"params\":{\"id\":7,\"stream\":\"stderr\",\"data\":\"aGVsbG8K\",\"encoding\":\"base64\"}}",
    );
    try std.testing.expect(f2 == .exec_output);
    try std.testing.expectEqual(@as(i64, 7), f2.exec_output.id);
    try std.testing.expectEqual(OutputStream.stderr, f2.exec_output.stream);
    try std.testing.expectEqualStrings("hello\n", f2.exec_output.data);

    // Error response
    const f3 = try parseProviderFrame(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32011,\"message\":\"gone\"}}",
    );
    try std.testing.expect(f3 == .response_err);
    try std.testing.expectEqual(ErrorCode.snapshot_not_found, f3.response_err.err.code);

    // Malformed & protocol violations
    try std.testing.expectError(error.InvalidJson, parseProviderFrame(arena, "{bad"));
    try std.testing.expectError(error.InvalidProtocol, parseProviderFrame(arena, "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}"));
    try std.testing.expectError(error.InvalidProtocol, parseProviderFrame(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":1,\"message\":\"x\"}}"));
    try std.testing.expectError(error.InvalidProtocol, parseProviderFrame(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"exec/output\",\"params\":{\"id\":1,\"stream\":\"bogus\",\"data\":\"x\"}}"));
}

fn fuzzSandboxProtocolWire(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (parseProviderFrame(arena, buf[0..len])) |frame| {
        switch (frame) {
            .response_ok => |r| {
                // Fuzzed JSON is expected to fail typed decoders; only OOM propagates.
                _ = decodeInitializeResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeAuthStatusResult(arena, r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeCreateResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeExecResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeKillResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeTransferBytes(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeListResult(arena, r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeRemoveResult(arena, r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeSnapshotCreateResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeSnapshotRemoveResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeConnectResult(arena, r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeSetupOptionsResult(arena, r.result) catch |e| if (e == error.OutOfMemory) return e;
                _ = decodeSetupApplyResult(r.result) catch |e| if (e == error.OutOfMemory) return e;
            },
            .response_err, .exec_output, .other_notification => {},
        }
    } else |e| if (e == error.OutOfMemory) return e;

    _ = parseRequestFrame(arena, buf[0..len]) catch |e| if (e == error.OutOfMemory) return e;
    _ = parseSnapshotId(buf[0..len], buf[0..len]);
}

test "sandbox_protocol_wire decodes or rejects JSON-RPC frames safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxProtocolWire, .{ .corpus = &@import("fuzz_corpus").sandbox_protocol_wire.* });
}
