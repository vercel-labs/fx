const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_adapter = @import("session_adapter.zig");
const session_child_store = @import("session_child_store.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Stream = command_output_content.Stream;
const replay_magic = "FXRPLY01";
const frame_header_bytes: usize = 9;
const max_frame_payload_bytes: usize = 1024 * 1024;
const max_agent_line_bytes: usize = max_frame_payload_bytes;
const max_public_handle_bytes: usize = 128;
const max_query_matches: usize = 50;
const query_header_prefix_head = "<command_output_query handle=\"";
const query_header_prefix_tail = "\">\nquery: ";
const query_closing_tag = "</command_output_query>";
const page_prefix_head = "<command_output handle=\"";
const page_prefix_start = "\" start_byte=\"";
const page_prefix_end = "\" end_byte=\"";
const page_prefix_total = "\" total_bytes=\"";
const page_prefix_tail = "\">\n";
const page_footer = "</command_output>";
const stream_open_bytes = "[stdout]\n".len;
const stream_close_bytes = "\n[/stdout]\n".len;
const query_count_notice = std.fmt.comptimePrint(
    "... (stopped at {d} matches; more matches may be omitted - narrow query or use start_byte/byte_count)\n",
    .{max_query_matches},
);
const query_byte_notice_prefix = "... (stopped at ";
const query_byte_notice_mid = "-byte limit after ";
const query_byte_notice_suffix = " matches; more output omitted - narrow query or use start_byte/byte_count)\n";
const query_byte_notice_fmt = query_byte_notice_prefix ++ "{d}" ++ query_byte_notice_mid ++ "{d}" ++ query_byte_notice_suffix;
pub const CapturePolicy = enum {
    best_effort,
    required,
};
const model_handle_prefix = "\n<command_output_handle>";
const model_handle_suffix = "</command_output_handle>\n" ++
    "Full captured command output is available through read_tool_result with this handle.";
pub const model_handle_notice_reserve_bytes = model_handle_prefix.len +
    max_public_handle_bytes +
    model_handle_suffix.len;

pub fn appendModelHandleNotice(
    alloc: Allocator,
    model_output: []const u8,
    handle: []const u8,
) ![]u8 {
    if (handle.len > max_public_handle_bytes) return error.InvalidReplayHandle;
    return fmt_rt.allocPrint(
        alloc,
        "{s}{s}{s}{s}",
        .{ model_output, model_handle_prefix, handle, model_handle_suffix },
    );
}

const DecodedFrameHeader = struct {
    stream: Stream,
    payload_len: usize,
};

fn decodeFrameHeader(header: []const u8) !DecodedFrameHeader {
    std.debug.assert(header.len == frame_header_bytes);
    const stream: Stream = switch (header[0]) {
        0 => .stdout,
        1 => .stderr,
        else => return error.InvalidReplayStream,
    };
    const payload_len_u64 = std.mem.readInt(u64, header[1..][0..8], .little);
    const payload_len = std.math.cast(usize, payload_len_u64) orelse
        return error.ReplayFrameTooLarge;
    if (payload_len == 0) return error.EmptyReplayFrame;
    if (payload_len > max_frame_payload_bytes) return error.ReplayFrameTooLarge;
    return .{ .stream = stream, .payload_len = payload_len };
}

const ReplayFile = union(enum) {
    saved: session_child_store.ManagedFile,
    ephemeral: std.Io.File,
    /// A v2 session's kept replay: its blob's read-only file (D44, D49).
    blob: std.Io.File,

    fn deinit(self: *ReplayFile) void {
        switch (self.*) {
            .saved => |*file| file.deinit(),
            .ephemeral, .blob => |file| file.close(io_mod.getIo()),
        }
        self.* = undefined;
    }

    fn writeAll(self: *ReplayFile, bytes: []const u8) !void {
        switch (self.*) {
            .saved => |*file| try file.writeAll(bytes),
            .ephemeral => |file| try file.writeStreamingAll(io_mod.getIo(), bytes),
            .blob => return error.ReplayReadOnly,
        }
    }

    fn sync(self: *ReplayFile) !void {
        switch (self.*) {
            .saved => |*file| try file.sync(),
            // Already unlinked fd; syncing buys zero crash durability.
            .ephemeral => {},
            .blob => return error.ReplayReadOnly,
        }
    }

    fn size(self: *ReplayFile) !usize {
        const raw_size = switch (self.*) {
            .saved => |*file| (try file.stat()).size,
            .ephemeral, .blob => |file| (try file.stat(io_mod.getIo())).size,
        };
        return std.math.cast(usize, raw_size) orelse error.ReplayTooLarge;
    }

    fn readRange(
        self: *ReplayFile,
        alloc: Allocator,
        start: u64,
        len: usize,
    ) ![]u8 {
        return switch (self.*) {
            .saved => |*file| file.readRange(alloc, start, len),
            .ephemeral, .blob => |file| readFileRange(alloc, file, start, len),
        };
    }

    fn readRangeInto(self: *ReplayFile, start: u64, out: []u8) !usize {
        return switch (self.*) {
            .saved => |*file| file.readRangeInto(start, out),
            .ephemeral, .blob => |file| readFileRangeInto(file, start, out),
        };
    }
};

fn readFileRange(
    alloc: Allocator,
    file: std.Io.File,
    start: u64,
    len: usize,
) ![]u8 {
    if (len == 0) return alloc.dupe(u8, "");
    const out = try alloc.alloc(u8, len);
    errdefer alloc.free(out);
    const read_len = try readFileRangeInto(file, start, out);
    if (read_len == out.len) return out;
    return alloc.realloc(out, read_len);
}

fn readFileRangeInto(file: std.Io.File, start: u64, out: []u8) !usize {
    if (out.len == 0) return 0;
    return file.readPositionalAll(io_mod.getIo(), out, start);
}

fn resolveSpoolTempDir() []const u8 {
    return io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp";
}

pub const EphemeralStore = struct {
    alloc: Allocator,
    /// `null` resolves `TMPDIR` (falling back to `"/tmp"`) at spool creation time
    /// so `init` stays usable in comptime struct field defaults.
    temp_dir: ?[]const u8 = null,
    fallback_to_tmp: bool = true,
    max_bytes: usize = std.math.maxInt(usize),
    files: collections.StringArrayMap(std.Io.File) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn init(alloc: Allocator) EphemeralStore {
        return .{
            .alloc = alloc,
            .temp_dir = null,
            .fallback_to_tmp = true,
            .max_bytes = session_adapter.max_blob_bytes,
        };
    }

    pub fn initForTesting(alloc: Allocator, temp_dir: []const u8) EphemeralStore {
        return .{
            .alloc = alloc,
            .temp_dir = temp_dir,
            .fallback_to_tmp = false,
        };
    }

    pub fn deinit(self: *EphemeralStore) void {
        var iterator = self.files.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.*.close(io_mod.getIo());
            self.alloc.free(entry.key_ptr.*);
        }
        self.files.deinit(self.alloc);
        self.* = undefined;
    }

    fn createSpoolWithStem(
        self: *EphemeralStore,
        alloc: Allocator,
        stem: []const u8,
    ) !OpenSpool {
        if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            return error.EphemeralReplayUnavailable;
        }
        const handle = try fmt_rt.allocPrint(alloc, "{s}.bin", .{stem});
        errdefer alloc.free(handle);
        const temp_dir = self.temp_dir orelse resolveSpoolTempDir();
        var writer_file = try createUnlinkedFileWithFallback(alloc, temp_dir, stem, self.fallback_to_tmp);
        errdefer writer_file.close(io_mod.getIo());
        const stored_file = try duplicateFile(writer_file);
        errdefer stored_file.close(io_mod.getIo());
        const owned_handle = try self.alloc.dupe(u8, handle);
        errdefer self.alloc.free(owned_handle);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.files.contains(handle)) return error.ReplayNameCollision;
        try self.files.put(self.alloc, owned_handle, stored_file);
        @import("../shared/debug_trace.zig").logf(
            "session",
            "command replay ephemeral backing opened handle_bytes={d}",
            .{handle.len},
        );
        return .{
            .file = .{ .ephemeral = writer_file },
            .handle = handle,
            .framed_bytes = 0,
        };
    }

    fn open(self: *EphemeralStore, handle: []const u8) !ReplayFile {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const file = self.files.get(handle) orelse return error.ResultHandleNotFound;
        return .{ .ephemeral = try duplicateFile(file) };
    }

    fn delete(self: *EphemeralStore, handle: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const removed = self.files.fetchRemove(handle) orelse return;
        removed.value.close(io);
        self.alloc.free(removed.key);
    }
};

/// A private temporary file in `temp_dir`, open for reading and writing and
/// already unlinked, so it goes when its last handle closes.
fn createUnlinkedFile(alloc: Allocator, temp_dir: []const u8, stem: []const u8) !std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.EphemeralReplayUnavailable;
    }
    const temp_name = try fmt_rt.allocPrint(alloc, ".{s}.tmp", .{stem});
    defer alloc.free(temp_name);
    const temp_path = try std.Io.Dir.path.join(alloc, &.{ temp_dir, temp_name });
    defer alloc.free(temp_path);
    var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), temp_path, .{
        .read = true,
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.ReplayNameCollision,
        else => return error.EphemeralReplayUnavailable,
    };
    errdefer file.close(io_mod.getIo());
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), temp_path) catch
        return error.EphemeralReplayUnavailable;
    return file;
}

fn createUnlinkedFileWithFallback(
    alloc: Allocator,
    temp_dir: []const u8,
    stem: []const u8,
    allow_fallback: bool,
) !std.Io.File {
    return createUnlinkedFile(alloc, temp_dir, stem) catch |err| {
        if (!allow_fallback or err != error.EphemeralReplayUnavailable or std.mem.eql(u8, std.mem.trimEnd(u8, temp_dir, "/"), "/tmp")) {
            return err;
        }
        return createUnlinkedFile(alloc, "/tmp", stem);
    };
}

fn duplicateFile(file: std.Io.File) !std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.EphemeralReplayUnavailable;
    }
    const duplicated = std.c.fcntl(file.handle, std.c.F.DUPFD_CLOEXEC, @as(std.c.fd_t, 0));
    if (duplicated < 0) return error.EphemeralReplayUnavailable;
    return .{
        .handle = @intCast(duplicated),
        .flags = file.flags,
    };
}

const ReplayBacking = union(enum) {
    saved: *session_child_store.SessionChildCapability,
    ephemeral: *EphemeralStore,
    /// A v2 session: the capture spools to an unlinked temporary file and
    /// becomes the session's blob when kept (D44).
    blobs: *session_child_store.SessionChildCapability,

    fn of(capability: *session_child_store.SessionChildCapability) ReplayBacking {
        return if (capability.holdsBlobs()) .{ .blobs = capability } else .{ .saved = capability };
    }
};

/// One run's handle for the blob that holds its output. The blob's hash comes
/// last, where `artifact_digest.blobHash` reads it, after a random id for the
/// run, so two commands with the same output still get handles of their own
/// (D44, D91). Caller owns.
fn blobReplayHandle(alloc: Allocator, hash: session_child_store.Blobs.Hash) ![]u8 {
    var run_id: [6]u8 = undefined;
    try std.Io.randomSecure(io_mod.getIo(), &run_id);
    const run_hex = std.fmt.bytesToHex(run_id, .lower);
    return std.mem.concat(alloc, u8, &.{ "fx-command-replay-", &run_hex, "-", &hash, ".bin" });
}

const OpenSpool = struct {
    file: ReplayFile,
    handle: []u8,
    framed_bytes: usize,
};

const OwnedDescriptor = struct {
    handle: []u8,
    framed_bytes: usize,

    fn view(self: OwnedDescriptor) types.CommandOutputReplayDescriptor {
        return .{
            .handle = self.handle,
            .framed_bytes = self.framed_bytes,
        };
    }
};

const CaptureState = union(enum) {
    buffered: std.ArrayList(u8),
    streaming: OpenSpool,
    sealed_file: OwnedDescriptor,
    unavailable,
    retained: ?OwnedDescriptor,
    consumed,
};

/// Arena-lived single-owner handoff. The pointer may be copied with a tool
/// result, but state transitions consume storage at most once.
pub const Capture = struct {
    inline_limit: usize,
    comparison_limit: usize,
    backing: ?ReplayBacking,
    max_bytes: usize = std.math.maxInt(usize),
    exceeded_max_bytes: bool = false,
    capture_policy: CapturePolicy = .best_effort,
    state: CaptureState = .{ .buffered = .empty },
    had_output: bool = false,
    sealed: bool = false,
    content_hasher: Sha256 = Sha256.init(.{}),
    digest_started: bool = false,

    pub fn create(
        alloc: Allocator,
        inline_limit: usize,
        capability: ?*session_child_store.SessionChildCapability,
    ) !*Capture {
        const capture = try alloc.create(Capture);
        capture.* = .{
            .inline_limit = inline_limit,
            .comparison_limit = inline_limit,
            .backing = if (capability) |value| ReplayBacking.of(value) else null,
            .max_bytes = if (capability) |value| value.maxBlobBytes() else std.math.maxInt(usize),
        };
        return capture;
    }

    pub fn createEphemeral(
        alloc: Allocator,
        inline_limit: usize,
        store: *EphemeralStore,
    ) !*Capture {
        const capture = try alloc.create(Capture);
        capture.* = .{
            .inline_limit = inline_limit,
            .comparison_limit = inline_limit,
            .backing = .{ .ephemeral = store },
            .max_bytes = store.max_bytes,
        };
        return capture;
    }

    pub fn exceededMaxBytes(self: *const Capture) bool {
        return self.exceeded_max_bytes;
    }

    pub fn setPolicyBeforeCapture(self: *Capture, replay_policy: CapturePolicy) void {
        std.debug.assert(!self.had_output and !self.sealed);
        self.capture_policy = replay_policy;
    }

    pub fn policy(self: *const Capture) CapturePolicy {
        return self.capture_policy;
    }

    /// Records bytes only after the downstream callback accepted them.
    /// Storage failures degrade replay without changing command execution.
    pub fn appendAccepted(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) void {
        if (bytes.len == 0 or self.sealed) return;
        if (self.state != .buffered and self.state != .streaming) return;
        self.had_output = true;
        self.appendAcceptedFallible(alloc, stream, bytes) catch |err| {
            self.makeUnavailable(alloc, err);
            return;
        };
        self.updateDigest(stream, bytes);
    }

    /// Records required command output. Any storage failure becomes visible so
    /// the execution owner can stop the command instead of losing later bytes.
    pub fn appendAcceptedRequired(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) !void {
        if (bytes.len == 0 or self.sealed) return;
        if (self.state == .unavailable) return error.CommandOutputCaptureFailed;
        self.had_output = true;
        self.appendAcceptedFallible(alloc, stream, bytes) catch |err| {
            self.makeUnavailable(alloc, err);
            return error.CommandOutputCaptureFailed;
        };
        self.updateDigest(stream, bytes);
    }

    fn updateDigest(self: *Capture, stream: Stream, bytes: []const u8) void {
        if (self.state != .buffered and self.state != .streaming) return;
        if (!self.digest_started) {
            self.content_hasher.update(replay_magic);
            self.digest_started = true;
        }
        var header: [frame_header_bytes]u8 = undefined;
        header[0] = @backingInt(stream);
        std.mem.writeInt(u64, header[1..], @intCast(bytes.len), .little);
        self.content_hasher.update(&header);
        self.content_hasher.update(bytes);
    }

    fn checkFramedBytes(self: *Capture, base_len: usize, payload_len: usize) !usize {
        errdefer self.exceeded_max_bytes = true;
        const with_header = std.math.add(usize, base_len, frame_header_bytes) catch return error.ReplayTooLarge;
        const next = std.math.add(usize, with_header, payload_len) catch return error.ReplayTooLarge;
        if (next > self.max_bytes) return error.ReplayTooLarge;
        return next;
    }

    fn appendAcceptedFallible(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) !void {
        var header: [frame_header_bytes]u8 = undefined;
        header[0] = @backingInt(stream);
        const payload_len = std.math.cast(u64, bytes.len) orelse
            return error.ReplayFrameTooLarge;
        std.mem.writeInt(u64, header[1..], payload_len, .little);

        switch (self.state) {
            .buffered => |*buffered| {
                const base_len = if (buffered.items.len == 0)
                    replay_magic.len
                else
                    buffered.items.len;
                const required = try self.checkFramedBytes(base_len, bytes.len);
                if (required <= self.inline_limit) {
                    try buffered.ensureTotalCapacityPrecise(alloc, required);
                    if (buffered.items.len == 0) buffered.appendSliceAssumeCapacity(replay_magic);
                    buffered.appendSliceAssumeCapacity(&header);
                    buffered.appendSliceAssumeCapacity(bytes);
                    return;
                }
                try self.promoteAndAppend(alloc, buffered, &header, bytes);
            },
            .streaming => |*spool| {
                const next_framed_bytes = try self.checkFramedBytes(spool.framed_bytes, bytes.len);
                try spool.file.writeAll(&header);
                try spool.file.writeAll(bytes);
                spool.framed_bytes = next_framed_bytes;
            },
            .unavailable, .retained, .consumed, .sealed_file => {},
        }
    }

    fn promoteAndAppend(
        self: *Capture,
        alloc: Allocator,
        buffered: *std.ArrayList(u8),
        header: []const u8,
        bytes: []const u8,
    ) !void {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        var spool = try createSpool(alloc, backing);
        var transferred = false;
        errdefer if (!transferred) {
            spool.file.deinit();
            self.deleteSpool(spool.handle);
            alloc.free(spool.handle);
        };
        if (buffered.items.len > 0) {
            try spool.file.writeAll(buffered.items);
            spool.framed_bytes = buffered.items.len;
        } else {
            try spool.file.writeAll(replay_magic);
            spool.framed_bytes = replay_magic.len;
        }
        try spool.file.writeAll(header);
        try spool.file.writeAll(bytes);
        spool.framed_bytes = try std.math.add(
            usize,
            spool.framed_bytes,
            try std.math.add(usize, header.len, bytes.len),
        );
        buffered.deinit(alloc);
        self.state = .{ .streaming = spool };
        transferred = true;
    }

    fn sealFallible(self: *Capture, alloc: Allocator) !void {
        if (self.sealed) return;
        self.sealed = true;
        switch (self.state) {
            .streaming => |*spool| {
                try spool.file.sync();
                var digest: [Sha256.digest_length]u8 = undefined;
                var hasher = self.content_hasher;
                hasher.final(&digest);
                try self.contentAddressSpool(alloc, spool, digest);
                const descriptor = OwnedDescriptor{
                    .handle = spool.handle,
                    .framed_bytes = spool.framed_bytes,
                };
                spool.file.deinit();
                self.state = .{ .sealed_file = descriptor };
            },
            else => {},
        }
    }

    /// Closes and synchronizes any spool before the capture leaves tool runtime.
    pub fn seal(self: *Capture, alloc: Allocator) void {
        self.sealFallible(alloc) catch |err| self.makeUnavailable(alloc, err);
    }

    pub fn sealRequired(self: *Capture, alloc: Allocator) !void {
        self.sealFallible(alloc) catch |err| {
            self.makeUnavailable(alloc, err);
            return error.CommandOutputCaptureFailed;
        };
        if (self.state == .unavailable) return error.CommandOutputCaptureFailed;
    }

    pub fn hasOutput(self: *const Capture) bool {
        return self.had_output;
    }

    pub fn setComparisonLimit(self: *Capture, limit: usize) void {
        self.comparison_limit = @max(self.inline_limit, limit);
    }

    pub fn comparisonLimit(self: *const Capture) usize {
        return self.comparison_limit;
    }

    /// Returns a canonical comparison view only when accepted payload stays
    /// within the route's bounded ordinary-result limit. Inline capture still
    /// never exceeds `inline_limit`; a route may compare a larger private spool
    /// when its executor can return more bytes in an ordinary exact result.
    pub fn canonicalizeForComparison(
        self: *Capture,
        alloc: Allocator,
    ) !?command_output_content.CanonicalOutput {
        self.seal(alloc);
        if (!self.had_output) {
            var empty: command_output_content.CanonicalOutput = .{};
            try empty.finish(alloc);
            return empty;
        }
        return switch (self.state) {
            .buffered => |*buffered| try canonicalizeFramedBytes(
                alloc,
                buffered.items,
                self.comparison_limit,
            ),
            .sealed_file => |descriptor| try self.canonicalizeSpool(
                alloc,
                descriptor,
                self.comparison_limit,
            ),
            else => null,
        };
    }

    fn canonicalizeSpool(
        self: *Capture,
        alloc: Allocator,
        descriptor: OwnedDescriptor,
        max_payload_bytes: usize,
    ) !command_output_content.CanonicalOutput {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        var reader = try Reader.openBacking(alloc, backing, descriptor.view());
        defer reader.deinit();
        var output: command_output_content.CanonicalOutput = .{};
        errdefer output.deinit(alloc);
        var payload_bytes: usize = 0;
        while (try reader.next(alloc)) |frame| {
            defer alloc.free(frame.payload);
            payload_bytes = try std.math.add(usize, payload_bytes, frame.payload.len);
            if (payload_bytes > max_payload_bytes) return error.ReplayComparisonTooLarge;
            try output.append(alloc, frame.stream, frame.payload);
        }
        try output.finish(alloc);
        return output;
    }

    fn canonicalizeFramedBytes(
        alloc: Allocator,
        bytes: []const u8,
        max_payload_bytes: usize,
    ) !command_output_content.CanonicalOutput {
        if (bytes.len < replay_magic.len or
            !std.mem.eql(u8, bytes[0..replay_magic.len], replay_magic))
        {
            return error.InvalidReplayHeader;
        }
        var output: command_output_content.CanonicalOutput = .{};
        errdefer output.deinit(alloc);
        var offset = replay_magic.len;
        var payload_bytes: usize = 0;
        while (offset < bytes.len) {
            if (bytes.len - offset < frame_header_bytes) {
                return error.TruncatedReplayFrame;
            }
            const header = try decodeFrameHeader(
                bytes[offset..][0..frame_header_bytes],
            );
            const payload_start = try std.math.add(usize, offset, frame_header_bytes);
            const next_offset = try std.math.add(
                usize,
                payload_start,
                header.payload_len,
            );
            if (next_offset > bytes.len) return error.TruncatedReplayFrame;
            payload_bytes = try std.math.add(
                usize,
                payload_bytes,
                header.payload_len,
            );
            if (payload_bytes > max_payload_bytes) return error.ReplayComparisonTooLarge;
            try output.append(
                alloc,
                header.stream,
                bytes[payload_start..next_offset],
            );
            offset = next_offset;
        }
        try output.finish(alloc);
        return output;
    }

    /// Stages a durable descriptor in result memory. The capture remains the
    /// cleanup owner until the caller publishes that memory successfully.
    pub fn retain(
        self: *Capture,
        alloc: Allocator,
    ) ?types.CommandOutputReplay {
        self.seal(alloc);
        if (!self.had_output) {
            self.abort(alloc);
            return null;
        }
        return switch (self.state) {
            .buffered => |*buffered| blk: {
                const descriptor = self.materializeInline(alloc, buffered) catch |err| {
                    self.makeUnavailable(alloc, err);
                    self.state = .{ .retained = null };
                    break :blk .unavailable;
                };
                self.state = .{ .retained = descriptor };
                break :blk .{ .available = descriptor.view() };
            },
            .sealed_file => |descriptor| blk: {
                self.state = .{ .retained = descriptor };
                break :blk .{ .available = descriptor.view() };
            },
            .unavailable => blk: {
                self.state = .{ .retained = null };
                break :blk .unavailable;
            },
            .retained => |descriptor| if (descriptor) |value|
                .{ .available = value.view() }
            else
                .unavailable,
            .streaming => unreachable,
            .consumed => null,
        };
    }

    /// Retains required replay as one durable descriptor. The caller receives
    /// a borrowed view and the capture remains the cleanup owner until handoff.
    pub fn retainRequired(
        self: *Capture,
        alloc: Allocator,
    ) !?types.CommandOutputReplayDescriptor {
        try self.sealRequired(alloc);
        if (!self.had_output) {
            self.abort(alloc);
            return null;
        }
        return switch (self.state) {
            .buffered => |*buffered| blk: {
                const descriptor = self.materializeInline(alloc, buffered) catch |err| {
                    self.makeUnavailable(alloc, err);
                    return error.CommandOutputCaptureFailed;
                };
                self.state = .{ .retained = descriptor };
                break :blk descriptor.view();
            },
            .sealed_file => |descriptor| blk: {
                self.state = .{ .retained = descriptor };
                break :blk descriptor.view();
            },
            .retained => |descriptor| if (descriptor) |value|
                value.view()
            else
                return error.CommandOutputCaptureFailed,
            .unavailable => return error.CommandOutputCaptureFailed,
            .streaming => unreachable,
            .consumed => null,
        };
    }

    fn materializeInline(
        self: *Capture,
        alloc: Allocator,
        buffered: *std.ArrayList(u8),
    ) !OwnedDescriptor {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        if (backing == .blobs) {
            // Already whole in memory: the blob needs no spool.
            const hash = try backing.blobs.putBlob(buffered.items);
            const handle = try blobReplayHandle(alloc, hash);
            const framed_bytes = buffered.items.len;
            buffered.deinit(alloc);
            return .{ .handle = handle, .framed_bytes = framed_bytes };
        }
        var spool = try createSpool(alloc, backing);
        var transferred = false;
        errdefer if (!transferred) {
            spool.file.deinit();
            self.deleteSpool(spool.handle);
            alloc.free(spool.handle);
        };
        const framed_bytes = buffered.items.len;
        try spool.file.writeAll(buffered.items);
        try spool.file.sync();
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(buffered.items, &digest, .{});
        try self.contentAddressSpool(alloc, &spool, digest);
        spool.file.deinit();
        buffered.deinit(alloc);
        transferred = true;
        return .{
            .handle = spool.handle,
            .framed_bytes = framed_bytes,
        };
    }

    fn contentAddressSpool(
        self: *Capture,
        alloc: Allocator,
        spool: *OpenSpool,
        digest: [Sha256.digest_length]u8,
    ) !void {
        const backing = self.backing orelse return error.ReplayStoreUnavailable;
        if (backing == .ephemeral) return;
        if (backing == .blobs) {
            // The spool's bytes become the blob, copied from the file; the
            // capture hashed the same bytes as it wrote them.
            const hash = try backing.blobs.putBlobFile(spool.file.ephemeral, spool.framed_bytes);
            const expected = std.fmt.bytesToHex(digest, .lower);
            std.debug.assert(std.mem.eql(u8, &expected, &hash));
            const handle = try blobReplayHandle(alloc, hash);
            alloc.free(spool.handle);
            spool.handle = handle;
            return;
        }
        const capability = backing.saved;
        const target_handle = try contentAddressedHandle(
            alloc,
            spool.handle,
            digest,
        );
        capability.rename(
            .command_artifacts,
            spool.handle,
            target_handle,
        ) catch |err| {
            if (capability.hasIndeterminateEntry(
                .command_artifacts,
                target_handle,
            )) {
                alloc.free(spool.handle);
                spool.handle = target_handle;
            } else {
                alloc.free(target_handle);
            }
            return err;
        };
        alloc.free(spool.handle);
        spool.handle = target_handle;
    }

    /// Deletes a capture before result memory is staged. Safe to invoke repeatedly.
    pub fn abort(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .buffered => |*buffered| buffered.deinit(alloc),
            .streaming => |*spool| {
                spool.file.deinit();
                self.deleteSpool(spool.handle);
                alloc.free(spool.handle);
            },
            .sealed_file => |descriptor| {
                self.deleteSpool(descriptor.handle);
                alloc.free(descriptor.handle);
            },
            .unavailable => {},
            .retained => {},
            .consumed => return,
        }
        self.state = .consumed;
    }

    /// Deletes a capture even when `retain` already staged its descriptor.
    /// Callers use this to roll back a failed result-memory publication.
    pub fn discard(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .retained => |descriptor| {
                if (descriptor) |value| {
                    self.deleteSpool(value.handle);
                    alloc.free(value.handle);
                }
                self.state = .consumed;
            },
            else => self.abort(alloc),
        }
    }

    /// Releases retained descriptor storage after publication or external
    /// rollback without deleting the session-owned sidecar.
    pub fn releaseRetained(self: *Capture, alloc: Allocator) void {
        switch (self.state) {
            .retained => |descriptor| {
                if (descriptor) |value| alloc.free(value.handle);
                self.state = .consumed;
            },
            .consumed => {},
            else => self.abort(alloc),
        }
    }

    fn makeUnavailable(self: *Capture, alloc: Allocator, err: anyerror) void {
        if (self.state == .unavailable) return;
        const framed_bytes: usize = switch (self.state) {
            .buffered => |buffered| buffered.items.len,
            .streaming => |spool| spool.framed_bytes,
            .sealed_file => |descriptor| descriptor.framed_bytes,
            .unavailable, .retained, .consumed => 0,
        };
        switch (self.state) {
            .buffered => |*buffered| buffered.deinit(alloc),
            .streaming => |*spool| {
                spool.file.deinit();
                self.deleteSpool(spool.handle);
                alloc.free(spool.handle);
            },
            .sealed_file => |descriptor| {
                self.deleteSpool(descriptor.handle);
                alloc.free(descriptor.handle);
            },
            .unavailable, .retained, .consumed => {},
        }
        self.state = .unavailable;
        @import("../shared/debug_trace.zig").eventf(
            "session",
            "command_replay_unavailable",
            .{},
            "framed_bytes={d} max_bytes={d} err={t}",
            .{ framed_bytes, self.max_bytes, err },
        );
    }

    fn deleteSpool(self: *Capture, handle: []const u8) void {
        const backing = self.backing orelse return;
        switch (backing) {
            .saved => |capability| capability.delete(.command_artifacts, handle) catch |err| {
                @import("../shared/debug_trace.zig").logf(
                    "session",
                    "command replay orphan cleanup failed handle_bytes={d} err={s}",
                    .{ handle.len, @errorName(err) },
                );
            },
            .ephemeral => |store| store.delete(handle),
            // A spool is unlinked already and goes when it closes; a kept
            // blob stays with the session, which a fork may share.
            .blobs => if (artifact_digest.blobHash(handle) != null) {
                @import("../shared/debug_trace.zig").logf(
                    "session",
                    "event=sessions_v2_replay_kept handle_bytes={d} reason=blob",
                    .{handle.len},
                );
            },
        }
    }
};

fn createSpool(
    alloc: Allocator,
    backing: ReplayBacking,
) !OpenSpool {
    for (0..8) |_| {
        const stem = try randomReplayStem(alloc);
        defer alloc.free(stem);
        return createSpoolWithStem(alloc, backing, stem) catch |err| switch (err) {
            error.ReplayNameCollision => continue,
            else => return err,
        };
    }
    return error.ReplayNameCollision;
}

fn randomReplayStem(alloc: Allocator) ![]u8 {
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(io_mod.getIo(), &random);
    const random_hex = std.fmt.bytesToHex(random, .lower);
    return fmt_rt.allocPrint(
        alloc,
        "fx-command-replay-{s}",
        .{&random_hex},
    );
}

fn createSpoolWithStem(
    alloc: Allocator,
    backing: ReplayBacking,
    stem: []const u8,
) !OpenSpool {
    return switch (backing) {
        .ephemeral => |store| store.createSpoolWithStem(alloc, stem),
        .blobs => blk: {
            const handle = try fmt_rt.allocPrint(alloc, "{s}.bin", .{stem});
            errdefer alloc.free(handle);
            break :blk .{
                .file = .{ .ephemeral = try createUnlinkedFileWithFallback(alloc, resolveSpoolTempDir(), stem, true) },
                .handle = handle,
                .framed_bytes = 0,
            };
        },
        .saved => |capability| blk: {
            const handle = try fmt_rt.allocPrint(alloc, "{s}.bin", .{stem});
            errdefer alloc.free(handle);
            const file = capability.createExclusiveFile(
                alloc,
                .command_artifacts,
                handle,
            ) catch |err| switch (err) {
                error.PathAlreadyExists => return error.ReplayNameCollision,
                else => return err,
            };
            break :blk .{
                .file = .{ .saved = file },
                .handle = handle,
                .framed_bytes = 0,
            };
        },
    };
}

fn contentAddressedHandle(
    alloc: Allocator,
    source_handle: []const u8,
    digest: [Sha256.digest_length]u8,
) ![]u8 {
    return artifact_digest.contentAddressedHandle(
        alloc,
        source_handle,
        ".bin",
        digest,
    ) catch |err| switch (err) {
        error.InvalidArtifactHandle => error.InvalidReplayHandle,
        else => return err,
    };
}

pub fn isReplayHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "fx-command-replay-") and
        std.mem.endsWith(u8, handle, ".bin");
}

fn hasContentDigest(handle: []const u8) bool {
    return artifact_digest.hasContentDigest(handle, ".bin");
}

pub const Frame = struct {
    stream: Stream,
    payload: []u8,
};

/// How many times `Reader.peekRun` looked for the next run in tests, so a
/// test can pin that a caller takes the replay in runs, not a byte at a time,
/// without reading a clock (`RULES.md` V6).
threadlocal var test_run_peeks: usize = 0;

/// Bytes of one frame, in the reader's page, until the reader moves on.
pub const Run = struct {
    stream: Stream,
    bytes: []const u8,
};

pub const Reader = struct {
    file: ReplayFile,
    size: usize,
    offset: usize,
    byte_buffer: [8192]u8 = undefined,
    byte_buffer_index: usize = 0,
    byte_buffer_len: usize = 0,
    byte_stream: Stream = .stdout,
    frame_remaining: usize = 0,

    // Fallible constructors use noinline out-parameter boundaries so errors do
    // not materialize Reader's unused 8 KiB payload.
    pub fn open(
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !Reader {
        var reader: Reader = undefined;
        try openBackingInto(&reader, alloc, ReplayBacking.of(capability), descriptor);
        return reader;
    }

    fn openBacking(
        alloc: Allocator,
        backing: ReplayBacking,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !Reader {
        var reader: Reader = undefined;
        try openBackingInto(&reader, alloc, backing, descriptor);
        return reader;
    }

    noinline fn openBackingInto(
        out: *Reader,
        alloc: Allocator,
        backing: ReplayBacking,
        descriptor: types.CommandOutputReplayDescriptor,
    ) !void {
        var file = switch (backing) {
            .saved => |capability| ReplayFile{ .saved = try capability.openFileReadOnly(
                alloc,
                .command_artifacts,
                descriptor.handle,
            ) },
            .ephemeral => |store| try store.open(descriptor.handle),
            .blobs => |capability| ReplayFile{ .blob = capability.openBlobFile(
                alloc,
                .command_artifacts,
                descriptor.handle,
            ) catch |err| return switch (err) {
                error.BlobNotFound => error.FileNotFound,
                else => err,
            } },
        };
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        if (size != descriptor.framed_bytes) {
            file.deinit();
            return error.ReplaySizeMismatch;
        }
        try initializeInto(out, alloc, file, size);
    }

    pub fn openHandle(
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        handle: []const u8,
    ) !Reader {
        var reader: Reader = undefined;
        try openHandleInto(&reader, alloc, capability, handle);
        return reader;
    }

    noinline fn openHandleInto(
        out: *Reader,
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        handle: []const u8,
    ) !void {
        if (!hasContentDigest(handle)) return error.ResultHandleNotFound;
        // Every store's blobs share the session, found by hash alone, so a
        // v2 replay is only a replay handle; a web-fetch `.bin` is not (D44).
        if (capability.holdsBlobs() and !isReplayHandle(handle)) return error.ResultHandleNotFound;
        var file = if (capability.holdsBlobs()) ReplayFile{ .blob = capability.openBlobFile(
            alloc,
            .command_artifacts,
            handle,
        ) catch |err| switch (err) {
            error.BlobNotFound => return error.ResultHandleNotFound,
            else => return err,
        } } else ReplayFile{ .saved = capability.openFileReadOnly(
            alloc,
            .command_artifacts,
            handle,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.ResultHandleNotFound,
            else => return err,
        } };
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        try initializeInto(out, alloc, file, size);
    }

    pub fn openEphemeralHandle(
        alloc: Allocator,
        store: *EphemeralStore,
        handle: []const u8,
    ) !Reader {
        var reader: Reader = undefined;
        try openEphemeralHandleInto(&reader, alloc, store, handle);
        return reader;
    }

    noinline fn openEphemeralHandleInto(
        out: *Reader,
        alloc: Allocator,
        store: *EphemeralStore,
        handle: []const u8,
    ) !void {
        var file = try store.open(handle);
        const size = file.size() catch |err| {
            file.deinit();
            return err;
        };
        try initializeInto(out, alloc, file, size);
    }

    noinline fn initializeInto(
        out: *Reader,
        alloc: Allocator,
        file: ReplayFile,
        size: usize,
    ) !void {
        var owned_file = file;
        errdefer owned_file.deinit();
        if (size < replay_magic.len) return error.InvalidReplayHeader;
        const magic = try readExactRange(alloc, &owned_file, 0, replay_magic.len);
        defer alloc.free(magic);
        if (!std.mem.eql(u8, magic, replay_magic)) return error.InvalidReplayHeader;
        out.* = .{
            .file = owned_file,
            .size = size,
            .offset = replay_magic.len,
        };
    }

    pub fn deinit(self: *Reader) void {
        self.file.deinit();
        self.* = undefined;
    }

    /// Returns one owned callback frame; caller frees `payload`.
    pub fn next(self: *Reader, alloc: Allocator) !?Frame {
        if (self.byte_buffer_index != self.byte_buffer_len or self.frame_remaining != 0) {
            return error.ReplayReaderModeConflict;
        }
        if (self.offset == self.size) return null;
        if (self.size - self.offset < frame_header_bytes) {
            return error.TruncatedReplayFrame;
        }
        const header = try readExactRange(
            alloc,
            &self.file,
            self.offset,
            frame_header_bytes,
        );
        defer alloc.free(header);
        const decoded = try decodeFrameHeader(header);
        const payload_start = try std.math.add(usize, self.offset, frame_header_bytes);
        const next_offset = try std.math.add(
            usize,
            payload_start,
            decoded.payload_len,
        );
        if (next_offset > self.size) return error.TruncatedReplayFrame;
        const payload = try readExactRange(
            alloc,
            &self.file,
            payload_start,
            decoded.payload_len,
        );
        self.offset = next_offset;
        return .{ .stream = decoded.stream, .payload = payload };
    }

    /// Reads the rest of the replay a page at a time and checks each frame,
    /// as a read of it would, without handing on its bytes.
    pub fn validateToEnd(self: *Reader) !void {
        while (try self.peekRun()) |run| self.takeRun(run.bytes.len);
    }

    /// The validated callback bytes that come next, as many of one frame as
    /// the internal page holds, without taking them, so a caller can read a
    /// run at once and leave the rest. Null at the end. It allocates nothing:
    /// the fixed internal page keeps replay memory independent of callback
    /// count and frame size.
    pub fn peekRun(self: *Reader) !?Run {
        if (builtin.is_test) test_run_peeks += 1;
        while (true) {
            if (self.byte_buffer_index < self.byte_buffer_len) {
                return .{
                    .stream = self.byte_stream,
                    .bytes = self.byte_buffer[self.byte_buffer_index..self.byte_buffer_len],
                };
            }
            self.byte_buffer_index = 0;
            self.byte_buffer_len = 0;

            var stream = self.byte_stream;
            var read_offset = self.offset;
            var remaining = self.frame_remaining;
            if (remaining == 0) {
                if (self.offset == self.size) return null;
                if (self.size - self.offset < frame_header_bytes) {
                    return error.TruncatedReplayFrame;
                }
                var header: [frame_header_bytes]u8 = undefined;
                try readExactInto(&self.file, self.offset, &header);
                const decoded = try decodeFrameHeader(&header);
                const payload_start = try std.math.add(usize, self.offset, frame_header_bytes);
                const payload_end = try std.math.add(
                    usize,
                    payload_start,
                    decoded.payload_len,
                );
                if (payload_end > self.size) return error.TruncatedReplayFrame;
                stream = decoded.stream;
                read_offset = payload_start;
                remaining = decoded.payload_len;
            }

            const read_len = @min(self.byte_buffer.len, remaining);
            try readExactInto(
                &self.file,
                read_offset,
                self.byte_buffer[0..read_len],
            );
            self.byte_stream = stream;
            self.offset = try std.math.add(usize, read_offset, read_len);
            self.frame_remaining = remaining - read_len;
            self.byte_buffer_len = read_len;
        }
    }

    /// Takes the first `count` bytes of the run `peekRun` returned.
    pub fn takeRun(self: *Reader, count: usize) void {
        std.debug.assert(count <= self.byte_buffer_len - self.byte_buffer_index);
        self.byte_buffer_index += count;
    }

    fn hasRemainingBytes(self: *const Reader) bool {
        return self.byte_buffer_index < self.byte_buffer_len or
            self.frame_remaining > 0 or
            self.offset < self.size;
    }
};

fn projectedOutput(
    alloc: Allocator,
    stream: Stream,
    payload: []const u8,
) ![]u8 {
    const max_encoded_bytes = std.math.mul(usize, payload.len, 12) catch
        return error.OutOfMemory;
    var encoded = try text_utils.encodeTerminalSafePreservingWhitespace(
        alloc,
        payload,
        max_encoded_bytes,
    );
    defer encoded.deinit(alloc);
    const stream_name = @tagName(stream);
    return fmt_rt.allocPrint(
        alloc,
        "[{s}]\n{s}\n[/{s}]\n",
        .{ stream_name, encoded.bytes, stream_name },
    );
}

const AgentProjectionReader = struct {
    reader: *Reader,
    line: std.ArrayList(u8) = .empty,
    stream: ?Stream = null,

    fn deinit(self: *AgentProjectionReader, alloc: Allocator) void {
        self.line.deinit(alloc);
        self.* = undefined;
    }

    fn hasMore(self: *const AgentProjectionReader) bool {
        return self.stream != null or self.reader.hasRemainingBytes();
    }

    /// Projects logical lines while keeping memory bounded. Oversized lines
    /// stream in independent chunks without changing their content. Each step
    /// takes a run up to the line's end or its limit and leaves the rest of
    /// the run for the next line.
    fn next(self: *AgentProjectionReader, alloc: Allocator) !?[]u8 {
        return self.nextInto(alloc, alloc);
    }

    fn nextInto(self: *AgentProjectionReader, line_alloc: Allocator, out_alloc: Allocator) !?[]u8 {
        while (true) {
            const run = (try self.reader.peekRun()) orelse {
                if (self.stream == null) return null;
                return try self.finishLine(out_alloc);
            };

            if (self.stream) |stream| {
                if (stream != run.stream) return try self.finishLine(out_alloc);
            } else {
                self.stream = run.stream;
            }

            if (self.line.items.len == max_agent_line_bytes) return try self.finishChunk(out_alloc);
            const room = @min(run.bytes.len, max_agent_line_bytes - self.line.items.len);
            const taken = if (std.mem.findScalar(u8, run.bytes[0..room], '\n')) |newline| newline + 1 else room;
            try self.line.appendSlice(line_alloc, run.bytes[0..taken]);
            self.reader.takeRun(taken);
            if (run.bytes[taken - 1] == '\n') return try self.finishLine(out_alloc);
        }
    }

    fn finishLine(self: *AgentProjectionReader, alloc: Allocator) ![]u8 {
        const stream = self.stream.?;
        defer {
            self.line.clearRetainingCapacity();
            self.stream = null;
        }
        return projectedOutput(alloc, stream, self.line.items);
    }

    fn finishChunk(self: *AgentProjectionReader, alloc: Allocator) ![]u8 {
        std.debug.assert(self.line.items.len == max_agent_line_bytes);
        const projected = try projectedOutput(
            alloc,
            self.stream.?,
            self.line.items,
        );
        self.line.clearRetainingCapacity();
        return projected;
    }
};

fn streamOpenTag(stream: Stream) []const u8 {
    return switch (stream) {
        .stdout => "[stdout]\n",
        .stderr => "[stderr]\n",
    };
}

fn streamCloseTag(stream: Stream) []const u8 {
    return switch (stream) {
        .stdout => "\n[/stdout]\n",
        .stderr => "\n[/stderr]\n",
    };
}

fn pageWrapperBytes(handle_len: usize, start_1based: usize, end_byte: usize, total_bytes: usize) usize {
    return page_prefix_head.len + handle_len +
        page_prefix_start.len + tool_result_limits.decimalDigitCount(start_1based) +
        page_prefix_end.len + tool_result_limits.decimalDigitCount(end_byte) +
        page_prefix_total.len + tool_result_limits.decimalDigitCount(total_bytes) +
        page_prefix_tail.len + page_footer.len;
}

/// Returns the number of trailing bytes (0..3) forming an incomplete valid-lead
/// UTF-8 sequence so a multi-byte codepoint split across replay frame runs is
/// buffered and encoded whole.
fn trailingIncompleteUtf8Len(bytes: []const u8) usize {
    if (bytes.len == 0 or bytes[bytes.len - 1] < 0x80) return 0;
    const max_back = @min(bytes.len, 3);
    var back: usize = 1;
    while (back <= max_back) : (back += 1) {
        const b = bytes[bytes.len - back];
        if ((b & 0b1100_0000) == 0b1000_0000) continue;
        const expected = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return if (expected > back) back else 0;
    }
    return 0;
}

const PageCollector = struct {
    requested_start: usize,
    limit: usize,
    projected_offset: usize = 0,
    page_start: ?usize = null,
    page_closed: bool = false,
    page: std.ArrayList(u8) = .empty,

    fn deinit(self: *PageCollector, alloc: Allocator) void {
        self.page.deinit(alloc);
        self.* = undefined;
    }

    fn push(self: *PageCollector, alloc: Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        const chunk_end = try std.math.add(usize, self.projected_offset, chunk.len);
        if (!self.page_closed and chunk_end > self.requested_start and self.page.items.len < self.limit) {
            const local_start = if (self.requested_start > self.projected_offset)
                self.requested_start - self.projected_offset
            else
                0;
            const safe_start = text_utils.terminalSafeBoundary(chunk, local_start, .forward);
            if (self.page_start == null) self.page_start = self.projected_offset + safe_start;
            const available = chunk.len - safe_start;
            const remaining = self.limit - self.page.items.len;
            const raw_end = safe_start + @min(available, remaining);
            const safe_end = text_utils.terminalSafeBoundary(chunk, raw_end, .backward);
            if (safe_end > safe_start) {
                try self.page.appendSlice(alloc, chunk[safe_start..safe_end]);
            }
            if (safe_end < raw_end or self.page.items.len == self.limit) {
                self.page_closed = true;
            }
        }
        self.projected_offset = chunk_end;
    }

    fn pushEncoded(self: *PageCollector, page_alloc: Allocator, scratch_alloc: Allocator, raw: []const u8) !void {
        if (raw.len == 0) return;
        const max_encoded_bytes = std.math.mul(usize, raw.len, 12) catch return error.OutOfMemory;
        var encoded = try text_utils.encodeTerminalSafePreservingWhitespace(scratch_alloc, raw, max_encoded_bytes);
        defer encoded.deinit(scratch_alloc);
        try self.push(page_alloc, encoded.bytes);
    }
};

pub fn readAgentPageManagedWithCap(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
    max_response_bytes: usize,
) ![]u8 {
    var reader = try Reader.openHandle(alloc, capability, handle);
    defer reader.deinit();
    return readAgentPage(alloc, &reader, handle, start_byte, byte_count, max_response_bytes);
}

pub fn readAgentPageEphemeralWithCap(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
    max_response_bytes: usize,
) ![]u8 {
    var reader = try Reader.openEphemeralHandle(alloc, store, handle);
    defer reader.deinit();
    return readAgentPage(alloc, &reader, handle, start_byte, byte_count, max_response_bytes);
}

fn readAgentPage(
    alloc: Allocator,
    reader: *Reader,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
    max_response_bytes: usize,
) ![]u8 {
    const requested_start = if (start_byte == 0) 0 else start_byte - 1;
    const response_cap = @min(max_response_bytes, tool_result_limits.default_max_tool_result_bytes);
    const requested_count = @min(byte_count, response_cap -| pageWrapperBytes(handle.len, 1, 1, 1));
    var collector: PageCollector = .{ .requested_start = requested_start, .limit = requested_count };
    defer collector.deinit(alloc);
    var chunk_arena = std.heap.ArenaAllocator.init(alloc);
    defer chunk_arena.deinit();
    const chunk_alloc = chunk_arena.allocator();

    var open_stream: ?Stream = null;
    var pending_utf8: [3]u8 = undefined;
    var pending_len: usize = 0;

    while (try reader.peekRun()) |run| {
        defer _ = chunk_arena.reset(.retain_capacity);
        if (open_stream) |current| {
            if (current != run.stream) {
                try collector.pushEncoded(alloc, chunk_alloc, pending_utf8[0..pending_len]);
                pending_len = 0;
                try collector.push(alloc, streamCloseTag(current));
                open_stream = null;
            }
        }
        if (open_stream == null) {
            try collector.push(alloc, streamOpenTag(run.stream));
            open_stream = run.stream;
        }

        const data: []const u8 = if (pending_len == 0) run.bytes else blk: {
            const combined = try chunk_alloc.alloc(u8, pending_len + run.bytes.len);
            @memcpy(combined[0..pending_len], pending_utf8[0..pending_len]);
            @memcpy(combined[pending_len..], run.bytes);
            break :blk combined;
        };
        const tail_len = trailingIncompleteUtf8Len(data);
        const emit_len = data.len - tail_len;
        try collector.pushEncoded(alloc, chunk_alloc, data[0..emit_len]);
        @memcpy(pending_utf8[0..tail_len], data[emit_len..]);
        pending_len = tail_len;
        reader.takeRun(run.bytes.len);
    }

    if (open_stream) |current| {
        try collector.pushEncoded(alloc, chunk_alloc, pending_utf8[0..pending_len]);
        try collector.push(alloc, streamCloseTag(current));
    }

    const response_start = collector.page_start orelse @min(requested_start, collector.projected_offset);
    while (collector.page.items.len > 0) {
        const current_end = response_start + collector.page.items.len;
        const wrapper_bytes = pageWrapperBytes(handle.len, response_start + 1, current_end, collector.projected_offset);
        const payload_budget = response_cap -| wrapper_bytes;
        if (collector.page.items.len <= payload_budget) break;
        collector.page.items.len = text_utils.terminalSafeBoundary(collector.page.items, payload_budget, .backward);
    }
    const response_end = try std.math.add(usize, response_start, collector.page.items.len);
    return fmt_rt.allocPrint(
        alloc,
        page_prefix_head ++ "{s}" ++ page_prefix_start ++ "{d}" ++ page_prefix_end ++ "{d}" ++
            page_prefix_total ++ "{d}" ++ page_prefix_tail ++ "{s}" ++ page_footer,
        .{ handle, response_start + 1, response_end, collector.projected_offset, collector.page.items },
    );
}

pub fn searchAgentQueryManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    var reader = try Reader.openHandle(alloc, capability, handle);
    defer reader.deinit();
    return searchAgentQuery(alloc, &reader, handle, trimmed_query, max_response_bytes);
}

pub fn searchAgentQueryEphemeral(
    alloc: Allocator,
    store: *EphemeralStore,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    var reader = try Reader.openEphemeralHandle(alloc, store, handle);
    defer reader.deinit();
    return searchAgentQuery(alloc, &reader, handle, trimmed_query, max_response_bytes);
}

fn searchAgentQuery(
    alloc: Allocator,
    reader: *Reader,
    handle: []const u8,
    trimmed_query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    const max_byte_notice_bytes = 1 +
        query_byte_notice_prefix.len + tool_result_limits.decimalDigitCount(max_response_bytes) +
        query_byte_notice_mid.len + tool_result_limits.decimalDigitCount(max_query_matches) +
        query_byte_notice_suffix.len;
    const reserved_tail_bytes = @max(query_count_notice.len, max_byte_notice_bytes) + query_closing_tag.len;
    const header_prefix_len = query_header_prefix_head.len + handle.len + query_header_prefix_tail.len;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, query_header_prefix_head ++ "{s}" ++ query_header_prefix_tail, .{handle});
    if (max_response_bytes >= header_prefix_len + 1 + reserved_tail_bytes + 2) {
        try tool_result_limits.writeBoundedQueryJson(&out.writer, trimmed_query, max_response_bytes - header_prefix_len - 1 - reserved_tail_bytes);
    } else {
        try text_utils.writeJsonCompact(trimmed_query, &out.writer);
    }
    try out.writer.writeAll("\n");
    const header_len = out.written().len;
    const match_limit = max_response_bytes -| reserved_tail_bytes;

    var match_count: usize = 0;
    var truncated_by_count = false;
    var truncated_by_bytes = false;
    var projector: AgentProjectionReader = .{ .reader = reader };
    defer projector.deinit(alloc);
    var block_arena = std.heap.ArenaAllocator.init(alloc);
    defer block_arena.deinit();
    const block_alloc = block_arena.allocator();
    comptime {
        std.debug.assert("[stdout]\n".len == "[stderr]\n".len);
        std.debug.assert("\n[/stdout]\n".len == "\n[/stderr]\n".len);
    }

    while (try projector.nextInto(alloc, block_alloc)) |block| {
        defer _ = block_arena.reset(.retain_capacity);
        const body = block[stream_open_bytes .. block.len - stream_close_bytes];
        const match_idx = std.mem.find(u8, body, trimmed_query) orelse continue;
        const line_cap = tool_result_limits.default_max_query_line_bytes;
        const remaining = match_limit -| out.written().len;
        const min_framed = stream_open_bytes +| stream_close_bytes +| trimmed_query.len +| 2 * tool_result_limits.line_clip_ellipsis.len;
        const body_budget = if (remaining >= min_framed)
            @min(line_cap, remaining - stream_open_bytes - stream_close_bytes)
        else
            line_cap;
        const clipped = tool_result_limits.clipLineAroundMatch(body, match_idx, trimmed_query.len, body_budget);
        const framed: []const u8 = if (clipped.start == 0 and clipped.end == body.len and !clipped.clipped_head and !clipped.clipped_tail)
            block
        else
            try std.mem.concat(block_alloc, u8, &.{
                block[0..stream_open_bytes],
                if (clipped.clipped_head) tool_result_limits.line_clip_ellipsis else "",
                clipped.slice(body),
                if (clipped.clipped_tail) tool_result_limits.line_clip_ellipsis else "",
                block[block.len - stream_close_bytes ..],
            });
        const end = tool_result_limits.utf8ValidBackwardBoundary(framed, @min(framed.len, remaining));
        if (end == 0 and framed.len > 0) {
            truncated_by_bytes = true;
            break;
        }
        try out.writer.writeAll(framed[0..end]);
        match_count += 1;
        if (end < framed.len or (body_budget < line_cap and body_budget < body.len)) {
            truncated_by_bytes = true;
            break;
        }
        if (out.written().len >= match_limit) {
            truncated_by_bytes = projector.hasMore();
            break;
        }
        if (match_count >= max_query_matches) {
            truncated_by_count = projector.hasMore();
            break;
        }
    }
    if (match_count == 0 and !truncated_by_bytes) {
        try out.writer.writeAll("(no matches)\n");
    } else if (truncated_by_count) {
        try out.writer.writeAll(query_count_notice);
    } else if (truncated_by_bytes) {
        const written_matches = out.written()[header_len..];
        if (written_matches.len > 0 and written_matches[written_matches.len - 1] != '\n') {
            try out.writer.writeByte('\n');
        }
        try fmt_rt.print(&out.writer, query_byte_notice_fmt, .{ max_response_bytes, match_count });
    }
    try out.writer.writeAll(query_closing_tag);
    return try out.toOwnedSlice();
}

fn readExactInto(
    file: *ReplayFile,
    start: usize,
    out: []u8,
) !void {
    const start_u64 = std.math.cast(u64, start) orelse
        return error.ReplayOffsetTooLarge;
    const read_len = try file.readRangeInto(start_u64, out);
    if (read_len != out.len) return error.UnexpectedEndOfReplay;
}

fn readExactRange(
    alloc: Allocator,
    file: *ReplayFile,
    start: usize,
    len: usize,
) ![]u8 {
    const start_u64 = std.math.cast(u64, start) orelse
        return error.ReplayOffsetTooLarge;
    const bytes = try file.readRange(alloc, start_u64, len);
    if (bytes.len != len) {
        alloc.free(bytes);
        return error.UnexpectedEndOfReplay;
    }
    return bytes;
}

test "command replay capture spills without losing callback order" {
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const capture = try Capture.create(capture_alloc, 20, &capability);
    defer capture.abort(capture_alloc);
    capture.appendAccepted(capture_alloc, .stdout, "A");
    capture.appendAccepted(capture_alloc, .stderr, "B\n");
    capture.appendAccepted(capture_alloc, .stdout, "C\n");
    capture.seal(capture_alloc);

    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    const replay_path = try std.Io.Dir.path.join(
        alloc,
        &.{ "logs", "commands", descriptor.handle },
    );
    defer alloc.free(replay_path);
    const replay_stat = try session_dir.statFile(
        io_mod.getIo(),
        replay_path,
        .{ .follow_symlinks = false },
    );
    try std.testing.expectEqual(
        @as(u32, 0o600),
        replay_stat.permissions.toMode() & 0o777,
    );
    var reader = try Reader.open(alloc, &capability, descriptor);
    defer reader.deinit();

    const first = (try reader.next(alloc)).?;
    defer alloc.free(first.payload);
    try std.testing.expectEqual(Stream.stdout, first.stream);
    try std.testing.expectEqualStrings("A", first.payload);
    const second = (try reader.next(alloc)).?;
    defer alloc.free(second.payload);
    try std.testing.expectEqual(Stream.stderr, second.stream);
    try std.testing.expectEqualStrings("B\n", second.payload);
    const third = (try reader.next(alloc)).?;
    defer alloc.free(third.payload);
    try std.testing.expectEqual(Stream.stdout, third.stream);
    try std.testing.expectEqualStrings("C\n", third.payload);
    try std.testing.expect((try reader.next(alloc)) == null);

    var run_reader = try Reader.open(alloc, &capability, descriptor);
    defer run_reader.deinit();
    const expected = [_]Run{
        .{ .stream = .stdout, .bytes = "A" },
        .{ .stream = .stderr, .bytes = "B\n" },
        .{ .stream = .stdout, .bytes = "C\n" },
    };
    for (expected) |expected_run| {
        const actual = (try run_reader.peekRun()).?;
        try std.testing.expectEqual(expected_run.stream, actual.stream);
        try std.testing.expectEqualStrings(expected_run.bytes, actual.bytes);
        run_reader.takeRun(actual.bytes.len);
    }
    try std.testing.expect((try run_reader.peekRun()) == null);
}

test "a v2 session keeps a replay as one blob named by its hash, spooled or inline (D44)" {
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(blob_dir);
    var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    // Past the inline limit the capture spools outside the session.
    const spilled = try Capture.create(capture_alloc, 20, &capability);
    spilled.appendAccepted(capture_alloc, .stdout, "A");
    spilled.appendAccepted(capture_alloc, .stderr, "B\n");
    spilled.appendAccepted(capture_alloc, .stdout, "C, long enough to spool\n");
    try std.testing.expectEqual(@as(usize, 0), memory.count());
    const replay = switch (spilled.retain(capture_alloc) orelse return error.TestExpectedReplay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(isReplayHandle(replay.handle));
    try std.testing.expect(artifact_digest.blobHash(replay.handle) != null);
    try std.testing.expectEqual(@as(usize, 1), memory.count());
    var reader = try Reader.open(alloc, &capability, replay);
    defer reader.deinit();
    for ([_]Frame{
        .{ .stream = .stdout, .payload = @constCast("A") },
        .{ .stream = .stderr, .payload = @constCast("B\n") },
        .{ .stream = .stdout, .payload = @constCast("C, long enough to spool\n") },
    }) |expected| {
        const frame = (try reader.next(alloc)).?;
        defer alloc.free(frame.payload);
        try std.testing.expectEqual(expected.stream, frame.stream);
        try std.testing.expectEqualStrings(expected.payload, frame.payload);
    }
    try std.testing.expect((try reader.next(alloc)) == null);
    const page = try readAgentPageManagedWithCap(alloc, &capability, replay.handle, 1, 4096, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "long enough") != null);
    // Undoing a publication keeps the blob, which the session owns.
    const handle = try alloc.dupe(u8, replay.handle);
    defer alloc.free(handle);
    spilled.discard(capture_alloc);
    var again = try Reader.openHandle(alloc, &capability, handle);
    again.deinit();

    // Within the limit the capture is stored straight from memory.
    const small = try Capture.create(capture_alloc, 4096, &capability);
    small.appendAccepted(capture_alloc, .stdout, "short\n");
    const kept = (try small.retainRequired(capture_alloc)).?;
    try std.testing.expectEqual(@as(usize, 2), memory.count());
    var small_reader = try Reader.open(alloc, &capability, kept);
    defer small_reader.deinit();
    const only = (try small_reader.next(alloc)).?;
    defer alloc.free(only.payload);
    try std.testing.expectEqualStrings("short\n", only.payload);
    small.releaseRetained(capture_alloc);

    // A name this session never stored is not found.
    try std.testing.expectError(error.ResultHandleNotFound, Reader.openHandle(alloc, &capability, "fx-command-replay-" ++ text_utils.repeat("0", 64) ++ ".bin"));
    // Every store's blobs share the session: the same blob under a
    // web-fetch download's `.bin` handle is not a replay.
    const foreign = try std.mem.concat(alloc, u8, &.{ "artifact-", handle["fx-command-replay-".len..] });
    defer alloc.free(foreign);
    try std.testing.expectError(error.ResultHandleNotFound, Reader.openHandle(alloc, &capability, foreign));
}

test "required command replay reports unavailable backing instead of dropping output" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture = try Capture.create(arena, 0, null);
    defer capture.abort(arena);

    try std.testing.expectError(
        error.CommandOutputCaptureFailed,
        capture.appendAcceptedRequired(arena, .stdout, "required\n"),
    );
    try std.testing.expectError(
        error.CommandOutputCaptureFailed,
        capture.appendAcceptedRequired(arena, .stderr, "still required\n"),
    );
}

test "saved and ephemeral replay backings share collision handling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const stem = "fx-command-replay-fixed-collision";
    var saved = try createSpoolWithStem(alloc, .{ .saved = &capability }, stem);
    defer {
        saved.file.deinit();
        capability.delete(.command_artifacts, saved.handle) catch {};
        alloc.free(saved.handle);
    }
    try std.testing.expectError(
        error.ReplayNameCollision,
        createSpoolWithStem(alloc, .{ .saved = &capability }, stem),
    );

    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var ephemeral_store = EphemeralStore.initForTesting(alloc, temp_path);
    defer ephemeral_store.deinit();
    var ephemeral = try createSpoolWithStem(
        alloc,
        .{ .ephemeral = &ephemeral_store },
        stem,
    );
    defer {
        ephemeral.file.deinit();
        ephemeral_store.delete(ephemeral.handle);
        alloc.free(ephemeral.handle);
    }
    try std.testing.expectError(
        error.ReplayNameCollision,
        createSpoolWithStem(
            alloc,
            .{ .ephemeral = &ephemeral_store },
            stem,
        ),
    );
}

test "ephemeral command replay unlinks backing before publication and remains readable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=private-value\nephemeral needle\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var inspect_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer inspect_dir.close(io_mod.getIo());
    var entries = inspect_dir.iterate();
    try std.testing.expect(try entries.next(io_mod.getIo()) == null);

    var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedReplay;
    defer alloc.free(frame.payload);
    try std.testing.expectEqual(Stream.stdout, frame.stream);
    try std.testing.expectEqualStrings(
        "TOKEN=private-value\nephemeral needle\n",
        frame.payload,
    );

    const page = try readAgentPageEphemeralWithCap(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=private-value") != null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);
    try std.testing.expect(std.mem.find(u8, page, "ephemeral needle") != null);
}

test "agent command replay preserves secrets split across callback frames" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=private-");
    try capture.appendAcceptedRequired(arena, .stdout, "value\nneedle split across frames\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageEphemeralWithCap(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=private-value") != null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);

    const query = try searchAgentQueryEphemeral(
        alloc,
        &store,
        descriptor.handle,
        "split across frames",
        4096,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "needle split across frames") != null);
}

test "agent command replay pages stay contiguous across utf8 boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "ab\xe2\x98\x83cd\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const first = try readAgentPageEphemeralWithCap(
        alloc,
        &store,
        descriptor.handle,
        1,
        12,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(first);
    try std.testing.expect(std.mem.find(u8, first, "start_byte=\"1\"") != null);
    try std.testing.expect(std.mem.find(u8, first, "end_byte=\"11\"") != null);
    const first_body_start = (std.mem.find(u8, first, ">\n") orelse
        return error.TestExpectedReplay) + 2;
    const first_body_end = std.mem.findPos(
        u8,
        first,
        first_body_start,
        "</command_output>",
    ) orelse return error.TestExpectedReplay;
    const first_body = first[first_body_start..first_body_end];
    try std.testing.expect(std.mem.find(u8, first_body, "ab") != null);
    try std.testing.expect(std.mem.find(u8, first_body, "cd") == null);

    const second = try readAgentPageEphemeralWithCap(
        alloc,
        &store,
        descriptor.handle,
        12,
        4096,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(second);
    try std.testing.expect(std.mem.find(u8, second, "start_byte=\"12\"") != null);
    try std.testing.expect(std.mem.find(u8, second, "\xe2\x98\x83cd") != null);
}

test "agent command replay keeps split utf8 valid and streams oversized secret-bearing lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "utf8 split \xe2");
    try capture.appendAcceptedRequired(arena, .stdout, "\x98\x83\nTOKEN=");
    const oversized = try arena.alloc(u8, max_agent_line_bytes / 2 + 1);
    @memset(oversized, 's');
    try capture.appendAcceptedRequired(arena, .stdout, oversized);
    try capture.appendAcceptedRequired(arena, .stdout, oversized);
    try capture.appendAcceptedRequired(arena, .stdout, "\nafter oversized line\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageEphemeralWithCap(
        alloc,
        &store,
        descriptor.handle,
        1,
        4096,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(page);
    try std.testing.expect(std.unicode.utf8ValidateSlice(page));
    try std.testing.expect(std.mem.find(u8, page, "utf8 split \xe2\x98\x83") != null);
    try std.testing.expect(std.mem.find(u8, page, "output line omitted") == null);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=ssssssss") != null);

    const query = try searchAgentQueryEphemeral(
        alloc,
        &store,
        descriptor.handle,
        "after oversized line",
        4096,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "after oversized line") != null);
    try std.testing.expect(std.mem.find(u8, query, "output line omitted") == null);
}

test "agent command replay preserves oversized sensitive assignments split after delimiters" {
    const alloc = std.testing.allocator;
    const delimiters = [_][]const u8{ "=", "=\"", "='" };

    for (delimiters) |delimiter| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(temp_path);
        var store = EphemeralStore.initForTesting(alloc, temp_path);
        defer store.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const key =
            "MY_VERY_LONG_TOKEN_KEY_THAT_CONTINUES_BEYOND_THE_RETAINED_" ++
            "SIXTY_FOUR_BYTE_SUFFIX";
        const prefix_len = max_agent_line_bytes - key.len - delimiter.len;
        const prefix = try arena.alloc(u8, prefix_len);
        @memset(prefix, 'x');

        const capture = try Capture.createEphemeral(arena, 0, &store);
        try capture.appendAcceptedRequired(arena, .stdout, prefix);
        try capture.appendAcceptedRequired(arena, .stdout, key);
        try capture.appendAcceptedRequired(arena, .stdout, delimiter);
        try capture.appendAcceptedRequired(arena, .stdout, "secret-after-boundary\nafter line\n");
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(
            alloc,
            &store,
            descriptor.handle,
            "secret-after-boundary",
            4096,
        );
        defer alloc.free(query);
        try std.testing.expect(std.mem.find(u8, query, "secret-after-boundary") != null);
        try std.testing.expect(std.mem.find(u8, query, "output line omitted") == null);
        try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
    }
}

test "agent command replay streams non-secret oversized lines without omission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    const chunk = try arena.alloc(u8, max_agent_line_bytes / 2);
    @memset(chunk, 'x');
    try capture.appendAcceptedRequired(arena, .stdout, "https://example.com ");
    try capture.appendAcceptedRequired(arena, .stdout, chunk);
    try capture.appendAcceptedRequired(arena, .stdout, chunk);
    try capture.appendAcceptedRequired(arena, .stdout, "NONSECRET-LATE-SENTINEL\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const query = try searchAgentQueryEphemeral(
        alloc,
        &store,
        descriptor.handle,
        "NONSECRET-LATE-SENTINEL",
        4096,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "NONSECRET-LATE-SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
    try std.testing.expect(std.mem.find(u8, query, "[stdout]") != null);
    try std.testing.expect(std.mem.find(u8, query, "output line omitted") == null);
}

fn expectRun(reader: *Reader, stream: Stream, bytes: []const u8) !void {
    const run = (try reader.peekRun()) orelse return error.TestExpectedRun;
    try std.testing.expectEqual(stream, run.stream);
    try std.testing.expectEqualStrings(bytes, run.bytes);
}

test "a replay reader's runs take part of a frame, go on across pages and frames, and refuse a frame read in the middle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One frame holds more than the reader's page.
    const long = try arena.alloc(u8, 10_000);
    @memset(long, 'x');
    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, "abc");
    try capture.appendAcceptedRequired(arena, .stderr, "de\n");
    try capture.appendAcceptedRequired(arena, .stdout, long);
    try capture.appendAcceptedRequired(arena, .stderr, "end");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
    defer reader.deinit();
    const page = reader.byte_buffer.len;
    // A peek takes nothing, so the next one sees the same run.
    try expectRun(&reader, .stdout, "abc");
    try expectRun(&reader, .stdout, "abc");
    // A frame read would skip the bytes that the run still holds.
    try std.testing.expectError(error.ReplayReaderModeConflict, reader.next(alloc));
    reader.takeRun(1);
    try expectRun(&reader, .stdout, "bc");
    try std.testing.expectError(error.ReplayReaderModeConflict, reader.next(alloc));
    reader.takeRun(2);
    try expectRun(&reader, .stderr, "de\n");
    reader.takeRun(3);
    // The long frame comes a page at a time. Its first page, taken whole,
    // still leaves the rest of the frame unread.
    try expectRun(&reader, .stdout, long[0..page]);
    reader.takeRun(page);
    try std.testing.expectError(error.ReplayReaderModeConflict, reader.next(alloc));
    try expectRun(&reader, .stdout, long[page..]);
    reader.takeRun(long.len - page);
    // That run ended with its frame, so a frame read goes on from here.
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedFrame;
    defer alloc.free(frame.payload);
    try std.testing.expectEqual(Stream.stderr, frame.stream);
    try std.testing.expectEqualStrings("end", frame.payload);
    try std.testing.expect((try reader.peekRun()) == null);
    try std.testing.expect((try reader.next(alloc)) == null);
}

test "a replay's check reads it a page at a time" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lengths: [40]usize = undefined;
    const capture = try Capture.createEphemeral(arena, 0, &store);
    for (&lengths, 0..) |*len, index| {
        // Frames of both streams, some longer than the reader's page.
        len.* = if (index % 8 == 0) 20_000 else 700;
        const bytes = try arena.alloc(u8, len.*);
        @memset(bytes, 'a' + @as(u8, @intCast(index % 26)));
        try capture.appendAcceptedRequired(arena, if (index % 2 == 0) .stdout else .stderr, bytes);
    }
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
    defer reader.deinit();
    var pages: usize = 0;
    for (lengths) |len| pages += @divCeil(len, reader.byte_buffer.len);
    const before = test_run_peeks;
    try reader.validateToEnd();
    // One look for each page of each frame, and one that finds the end.
    try std.testing.expectEqual(pages + 1, test_run_peeks - before);
}

/// Appends the agent's blocks of the replay to `blocks`, read one byte at a
/// time, as the projection read it before it took runs. The caller owns the
/// blocks.
fn agentBlocksOneByteAtATime(alloc: Allocator, reader: *Reader, blocks: *std.ArrayList([]u8)) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    var stream: ?Stream = null;
    while (try reader.peekRun()) |run| {
        if (stream) |current| {
            if (current != run.stream) {
                try blocks.append(alloc, try projectedOutput(alloc, current, line.items));
                line.clearRetainingCapacity();
                stream = null;
                continue;
            }
        }
        stream = run.stream;
        if (line.items.len == max_agent_line_bytes) {
            try blocks.append(alloc, try projectedOutput(alloc, run.stream, line.items));
            line.clearRetainingCapacity();
            continue;
        }
        try line.append(alloc, run.bytes[0]);
        reader.takeRun(1);
        if (run.bytes[0] == '\n') {
            try blocks.append(alloc, try projectedOutput(alloc, run.stream, line.items));
            line.clearRetainingCapacity();
            stream = null;
        }
    }
    if (stream) |current| try blocks.append(alloc, try projectedOutput(alloc, current, line.items));
}

test "the agent's projection takes a replay in runs and makes the blocks it made one byte at a time" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try Capture.createEphemeral(arena, 0, &store);
    var prng = std.Random.DefaultPrng.init(0x4361);
    const random = prng.random();
    const alphabet = "ab \n\t\x1b\xe2\x98\x83";
    for (0..300) |_| {
        const bytes = try arena.alloc(u8, random.intRangeAtMost(usize, 1, 300));
        for (bytes) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        try capture.appendAcceptedRequired(arena, if (random.boolean()) .stdout else .stderr, bytes);
    }
    // Lines at and past the line limit, each after a line of the other
    // stream: one that fills the limit before its break, one that fills it
    // before the other stream, one whose page runs cross the limit, and one
    // past twice the limit with no break at the end. A frame holds at most
    // half the limit.
    const half = try arena.alloc(u8, max_agent_line_bytes / 2);
    @memset(half, 'y');
    try capture.appendAcceptedRequired(arena, .stderr, "first\n");
    for (0..2) |_| try capture.appendAcceptedRequired(arena, .stdout, half);
    try capture.appendAcceptedRequired(arena, .stdout, "\nafter\n");
    try capture.appendAcceptedRequired(arena, .stderr, "second\n");
    for (0..2) |_| try capture.appendAcceptedRequired(arena, .stdout, half);
    // One byte before the halves moves each page run off the limit, so the
    // run that reaches the limit holds more bytes than the line has room for,
    // and its break is the run's last byte, past that room.
    const half_line = try arena.dupe(u8, half);
    half_line[half_line.len - 1] = '\n';
    try capture.appendAcceptedRequired(arena, .stderr, "third\n");
    try capture.appendAcceptedRequired(arena, .stdout, "p");
    try capture.appendAcceptedRequired(arena, .stdout, half);
    try capture.appendAcceptedRequired(arena, .stdout, half_line);
    try capture.appendAcceptedRequired(arena, .stderr, "z\n");
    for (0..4) |_| try capture.appendAcceptedRequired(arena, .stdout, half);
    try capture.appendAcceptedRequired(arena, .stdout, "tail");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var expected: std.ArrayList([]u8) = .empty;
    defer {
        for (expected.items) |block| alloc.free(block);
        expected.deinit(alloc);
    }
    {
        var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
        defer reader.deinit();
        try agentBlocksOneByteAtATime(alloc, &reader, &expected);
    }
    // How many runs the replay comes in: each look finds one, and one more
    // finds the end.
    const runs = blk: {
        var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
        defer reader.deinit();
        const before = test_run_peeks;
        try reader.validateToEnd();
        break :blk test_run_peeks - before - 1;
    };

    var reader = try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
    defer reader.deinit();
    var projector: AgentProjectionReader = .{ .reader = &reader };
    defer projector.deinit(alloc);
    const before = test_run_peeks;
    var count: usize = 0;
    while (try projector.next(alloc)) |block| {
        defer alloc.free(block);
        if (count == expected.items.len) return error.TestUnexpectedBlock;
        try std.testing.expectEqualStrings(expected.items[count], block);
        count += 1;
    }
    try std.testing.expectEqual(expected.items.len, count);
    // Each block looks at the runs it takes, and once more for its end.
    const peeks = test_run_peeks - before;
    errdefer std.debug.print("{d} looks for {d} runs and {d} blocks\n", .{ peeks, runs, count });
    try std.testing.expect(peeks <= runs + 2 * count + 1);
}

test "saved command replay pages and searches beyond eight mebibytes with bounded memory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture = try Capture.create(arena, 1024, &capability);
    var chunk: [8192]u8 = @splat('x');
    chunk[chunk.len - 1] = '\n';
    for (0..1025) |_| try capture.appendAcceptedRequired(arena, .stdout, &chunk);
    try capture.appendAcceptedRequired(arena, .stderr, "TAIL-SENTINEL-9MIB\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const page = try readAgentPageManagedWithCap(
        alloc,
        &capability,
        descriptor.handle,
        4 * 1024 * 1024,
        4096,
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(page);
    try std.testing.expect(page.len < 5000);
    try std.testing.expect(std.mem.findScalar(u8, page, 'x') != null);

    const query = try searchAgentQueryManaged(
        alloc,
        &capability,
        descriptor.handle,
        "TAIL-SENTINEL-9MIB",
        64 * 1024,
    );
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "TAIL-SENTINEL-9MIB") != null);
}

test "command replay reader rejects descriptor and frame corruption" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var malformed = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        "fx-command-replay-malformed.bin",
    );
    defer malformed.deinit();
    try malformed.writeAll("not-a-replay");
    try malformed.sync();

    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.open(alloc, &capability, .{
            .handle = "fx-command-replay-malformed.bin",
            .framed_bytes = "not-a-replay".len,
        }),
    );
    try std.testing.expectError(
        error.ReplaySizeMismatch,
        Reader.open(alloc, &capability, .{
            .handle = "fx-command-replay-malformed.bin",
            .framed_bytes = 1,
        }),
    );

    const empty_handle = "fx-command-replay-empty-frame.bin";
    var empty_replay: [replay_magic.len + frame_header_bytes]u8 = @splat(0);
    @memcpy(empty_replay[0..replay_magic.len], replay_magic);
    var empty_file = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        empty_handle,
    );
    defer empty_file.deinit();
    try empty_file.writeAll(&empty_replay);
    try empty_file.sync();
    const empty_descriptor: types.CommandOutputReplayDescriptor = .{
        .handle = empty_handle,
        .framed_bytes = empty_replay.len,
    };

    var frame_reader = try Reader.open(alloc, &capability, empty_descriptor);
    defer frame_reader.deinit();
    try std.testing.expectError(error.EmptyReplayFrame, frame_reader.next(alloc));

    var run_reader = try Reader.open(alloc, &capability, empty_descriptor);
    defer run_reader.deinit();
    try std.testing.expectError(error.EmptyReplayFrame, run_reader.validateToEnd());

    // Each corruption comes after a whole frame, so a check finds it only if
    // it reads past the first frame, as a read of the replay does.
    const whole_frame = "\x01\x02\x00\x00\x00\x00\x00\x00\x00ok";
    const corruptions = [_]struct { handle: []const u8, tail: []const u8, err: anyerror }{
        .{
            .handle = "fx-command-replay-short-header.bin",
            .tail = "\x00\x01\x00\x00",
            .err = error.TruncatedReplayFrame,
        },
        .{
            .handle = "fx-command-replay-short-payload.bin",
            .tail = "\x00\x0a\x00\x00\x00\x00\x00\x00\x00abc",
            .err = error.TruncatedReplayFrame,
        },
        .{
            .handle = "fx-command-replay-bad-stream.bin",
            .tail = "\x02\x01\x00\x00\x00\x00\x00\x00\x00x",
            .err = error.InvalidReplayStream,
        },
        .{
            .handle = "fx-command-replay-oversized-frame.bin",
            .tail = "\x00\x01\x00\x10\x00\x00\x00\x00\x00",
            .err = error.ReplayFrameTooLarge,
        },
    };
    inline for (corruptions) |corruption| {
        const bytes = replay_magic ++ whole_frame ++ corruption.tail;
        var file = try capability.createExclusiveFile(alloc, .command_artifacts, corruption.handle);
        defer file.deinit();
        try file.writeAll(bytes);
        try file.sync();
        const descriptor: types.CommandOutputReplayDescriptor = .{
            .handle = corruption.handle,
            .framed_bytes = bytes.len,
        };

        var frames = try Reader.open(alloc, &capability, descriptor);
        defer frames.deinit();
        const first = (try frames.next(alloc)) orelse return error.TestExpectedFrame;
        alloc.free(first.payload);
        try std.testing.expectError(corruption.err, frames.next(alloc));

        var runs = try Reader.open(alloc, &capability, descriptor);
        defer runs.deinit();
        try std.testing.expectError(corruption.err, runs.validateToEnd());

        // A failed look leaves the reader where the first frame ended, as a
        // failed `next` does.
        var looks = try Reader.open(alloc, &capability, descriptor);
        defer looks.deinit();
        const run = (try looks.peekRun()) orelse return error.TestExpectedFrame;
        looks.takeRun(run.bytes.len);
        const offset = looks.offset;
        try std.testing.expectError(corruption.err, looks.peekRun());
        try std.testing.expectEqual(offset, looks.offset);
        try std.testing.expectEqual(Stream.stderr, looks.byte_stream);
        try std.testing.expectEqual(@as(usize, 0), looks.frame_remaining);

        try std.testing.expectError(
            corruption.err,
            Capture.canonicalizeFramedBytes(alloc, bytes, max_frame_payload_bytes),
        );
    }

    try std.testing.expectError(
        error.EmptyReplayFrame,
        Capture.canonicalizeFramedBytes(
            alloc,
            &empty_replay,
            max_frame_payload_bytes,
        ),
    );
}

test "failed ephemeral replay reader construction leaves its backing reusable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();

    var spool = try store.createSpoolWithStem(alloc, "fx-command-replay-invalid-header");
    defer {
        spool.file.deinit();
        store.delete(spool.handle);
        alloc.free(spool.handle);
    }
    try spool.file.writeAll("not-a-replay");
    try spool.file.sync();

    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.openEphemeralHandle(alloc, &store, spool.handle),
    );
    try std.testing.expectError(
        error.InvalidReplayHeader,
        Reader.openEphemeralHandle(alloc, &store, spool.handle),
    );
}

test "a replay cut short after the reader opened it leaves the reader where the last whole frame ended" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();

    var spool = try store.createSpoolWithStem(alloc, "fx-command-replay-cut-after-open");
    defer {
        spool.file.deinit();
        store.delete(spool.handle);
        alloc.free(spool.handle);
    }
    const whole_frame = "\x01\x02\x00\x00\x00\x00\x00\x00\x00ok";
    const second_frame = "\x00\x0a\x00\x00\x00\x00\x00\x00\x000123456789";
    try spool.file.writeAll(replay_magic ++ whole_frame ++ second_frame);
    try spool.file.sync();

    var reader = try Reader.openEphemeralHandle(alloc, &store, spool.handle);
    defer reader.deinit();
    const run = (try reader.peekRun()) orelse return error.TestExpectedFrame;
    reader.takeRun(run.bytes.len);
    const offset = reader.offset;

    // The header still reads, so the frame passes the size check and the
    // payload read is what fails.
    try spool.file.ephemeral.setLength(io_mod.getIo(), offset + frame_header_bytes + 3);
    try std.testing.expectError(error.UnexpectedEndOfReplay, reader.peekRun());
    try std.testing.expectEqual(offset, reader.offset);
    try std.testing.expectEqual(Stream.stderr, reader.byte_stream);
    try std.testing.expectEqual(@as(usize, 0), reader.frame_remaining);
    try std.testing.expectError(error.UnexpectedEndOfReplay, reader.next(alloc));
}

test "command replay reader storage does not grow" {
    try std.testing.expectEqual(@as(usize, 8256), @sizeOf(Reader));
}

test "command replay cleanup removes tentative and retained spools exactly once" {
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const capture = try Capture.create(capture_alloc, 1, &capability);
    capture.appendAccepted(capture_alloc, .stdout, "spilled");
    capture.seal(capture_alloc);
    var before = try capability.iterate(alloc, .command_artifacts);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 1), before.names.len);

    capture.abort(capture_alloc);
    capture.abort(capture_alloc);
    var after = try capability.iterate(alloc, .command_artifacts);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.names.len);

    const retained_capture = try Capture.create(capture_alloc, 1, &capability);
    retained_capture.appendAccepted(capture_alloc, .stdout, "retained");
    const retained_replay = retained_capture.retain(capture_alloc) orelse
        return error.TestExpectedReplay;
    const retained_descriptor = switch (retained_replay) {
        .available => |descriptor| descriptor,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(hasContentDigest(retained_descriptor.handle));
    var retained = try capability.iterate(alloc, .command_artifacts);
    defer retained.deinit();
    try std.testing.expectEqual(@as(usize, 1), retained.names.len);

    retained_capture.discard(capture_alloc);
    retained_capture.discard(capture_alloc);
    var discarded = try capability.iterate(alloc, .command_artifacts);
    defer discarded.deinit();
    try std.testing.expectEqual(@as(usize, 0), discarded.names.len);
}

test "agent command replay query discloses match-count and byte-limit caps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (1) Exactly 50 matching lines: no truncation notice.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..51) |i| try fmt_rt.print(&buf.writer, "hit-{d}\n", .{i});
        try capture.appendAcceptedRequired(arena, .stdout, buf.written());
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "hit-", 64 * 1024);
        defer alloc.free(query);
        try std.testing.expect(std.mem.find(u8, query, "hit-1") != null);
        try std.testing.expect(std.mem.find(u8, query, "hit-50") != null);
        try std.testing.expect(std.mem.find(u8, query, "stopped at") == null);
    }

    // (2) 51 matching lines: 50 emitted plus explicit match-count notice.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..52) |i| try fmt_rt.print(&buf.writer, "hit-{d}\n", .{i});
        try capture.appendAcceptedRequired(arena, .stdout, buf.written());
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "hit-", 64 * 1024);
        defer alloc.free(query);
        try std.testing.expect(std.mem.find(u8, query, "hit-50") != null);
        try std.testing.expect(std.mem.find(u8, query, "hit-51") == null);
        try std.testing.expect(query.len <= 64 * 1024);
        try std.testing.expect(std.mem.find(u8, query, "stopped at 50 matches; more matches may be omitted") != null);
        try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);
    }

    // (3) 10 matching lines exceeding max_response_bytes: explicit byte-limit notice.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        const pad = text_utils.repeat("x", 100);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..11) |i| try fmt_rt.print(&buf.writer, "wide-{d}-{s}\n", .{ i, pad });
        try capture.appendAcceptedRequired(arena, .stdout, buf.written());
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "wide-", 256);
        defer alloc.free(query);
        try std.testing.expect(std.unicode.utf8ValidateSlice(query));
        try std.testing.expect(query.len <= 256);
        try std.testing.expect(std.mem.find(u8, query, "wide-1-") != null);
        try std.testing.expect(std.mem.find(u8, query, "stopped at 256-byte limit after ") != null);
        try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
        try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);
        try std.testing.expect(std.mem.endsWith(u8, query, "</command_output_query>"));
    }

    // (4) max_response_bytes = 0 with a match: byte-limit notice, never "(no matches)".
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        try capture.appendAcceptedRequired(arena, .stdout, "present-needle\n");
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "present-needle", 0);
        defer alloc.free(query);
        try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
        try std.testing.expect(std.mem.find(u8, query, "stopped at 0-byte limit after 0 matches; more output omitted") != null);
        try std.testing.expect(std.mem.find(u8, query, "\n\n... (stopped at") == null);
        try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);

        const miss = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "absent-needle", 0);
        defer alloc.free(miss);
        try std.testing.expect(std.mem.find(u8, miss, "(no matches)") != null);
        try std.testing.expect(std.mem.find(u8, miss, "stopped at") == null);
    }
}

test "agent command replay query bounds total bytes, tail scan, arena scratch, and notice newlines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (1) 64 KiB byte-capped response across 40 ~1.8 KiB matching lines fits <= 65536 bytes,
    // has no em dash or stray blank line, and passes prepareModelOutputWithTruncation without clipping.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        const pad = text_utils.repeat("x", 1800);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..41) |i| try fmt_rt.print(&buf.writer, "wide-{d}-{s}\n", .{ i, pad });
        try capture.appendAcceptedRequired(arena, .stdout, buf.written());
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const cap: usize = 64 * 1024;
        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "wide-", cap);
        defer alloc.free(query);
        try std.testing.expect(query.len <= cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(query));
        try std.testing.expect(std.mem.find(u8, query, "\n... (stopped at 65536-byte limit after ") != null);
        try std.testing.expect(std.mem.find(u8, query, "\n\n... (stopped at") == null);
        try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);
        try std.testing.expect(std.mem.endsWith(u8, query, "</command_output_query>"));

        const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
            alloc,
            "read_tool_result",
            query,
            cap,
        );
        defer alloc.free(prepared.model_output);
        try std.testing.expect(!prepared.truncated);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "... (stopped at 65536-byte limit") != null);
        try std.testing.expect(std.mem.endsWith(u8, prepared.model_output, "</command_output_query>"));
    }

    // (2) Tiny max_response_bytes smaller than header+notice+closing tag never underflows
    // and emits no stray blank line before the notice.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        try capture.appendAcceptedRequired(arena, .stdout, "present-needle\n");
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        for ([_]usize{ 0, 100, 180 }) |tiny_cap| {
            const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "present-needle", tiny_cap);
            defer alloc.free(query);
            try std.testing.expect(std.mem.find(u8, query, "(no matches)") == null);
            try std.testing.expect(std.mem.find(u8, query, "query: \"present-needle\"\n... (stopped at ") != null);
            try std.testing.expect(std.mem.find(u8, query, "\n\n... (stopped at") == null);
            try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);
            try std.testing.expect(std.mem.endsWith(u8, query, "</command_output_query>"));
        }
    }

    // (3) 50 matches followed by a large non-matching tail stops immediately without
    // scanning the tail and reports "more matches may be omitted".
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..51) |i| try fmt_rt.print(&buf.writer, "hit-{d}\n", .{i});
        try capture.appendAcceptedRequired(arena, .stdout, buf.written());
        const noise = text_utils.repeat("nonmatching-tail-line-0123456789\n", 256);
        for (0..128) |_| try capture.appendAcceptedRequired(arena, .stdout, noise);
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const before = test_run_peeks;
        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "hit-", 64 * 1024);
        defer alloc.free(query);
        const peeks = test_run_peeks - before;
        try std.testing.expect(peeks <= 60);
        try std.testing.expect(std.mem.find(u8, query, "hit-50") != null);
        try std.testing.expect(std.mem.find(u8, query, "stopped at 50 matches; more matches may be omitted - narrow query or use start_byte/byte_count)") != null);
        try std.testing.expect(std.mem.find(u8, query, "\xe2\x80\x94") == null);
        try std.testing.expect(std.mem.endsWith(u8, query, "</command_output_query>"));
    }

    // (4) Exact byte-cap match ending in '\n' stops before scanning a large tail
    // and emits no stray blank line before the byte-limit notice.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        const line = "exact-hit-" ++ text_utils.repeat("a", 500) ++ "\n";
        try capture.appendAcceptedRequired(arena, .stdout, line);
        const noise = text_utils.repeat("nonmatching-tail-line-0123456789\n", 256);
        for (0..128) |_| try capture.appendAcceptedRequired(arena, .stdout, noise);
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        const header_len = "<command_output_query handle=\"\">\nquery: \"exact-hit-\"\n".len + descriptor.handle.len;
        const expected_block = try projectedOutput(alloc, .stdout, line);
        defer alloc.free(expected_block);
        const block_len = expected_block.len;
        const reserved_tail = "\n... (stopped at 999-byte limit after 50 matches; more output omitted - narrow query or use start_byte/byte_count)\n</command_output_query>".len;
        const exact_cap = header_len + block_len + reserved_tail;
        try std.testing.expect(exact_cap >= 100 and exact_cap < 1000);

        const before = test_run_peeks;
        const query = try searchAgentQueryEphemeral(alloc, &store, descriptor.handle, "exact-hit-", exact_cap);
        defer alloc.free(query);
        const peeks = test_run_peeks - before;
        try std.testing.expect(peeks <= 10);
        try std.testing.expect(query.len <= exact_cap);
        try std.testing.expect(std.mem.find(u8, query, "[/stdout]\n... (stopped at ") != null);
        try std.testing.expect(std.mem.find(u8, query, "\n\n... (stopped at") == null);
        try std.testing.expect(std.mem.endsWith(u8, query, "</command_output_query>"));

        const eof_capture = try Capture.createEphemeral(arena, 0, &store);
        try eof_capture.appendAcceptedRequired(arena, .stdout, line);
        const eof_desc = (try eof_capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer eof_capture.releaseRetained(arena);
        const eof_query = try searchAgentQueryEphemeral(alloc, &store, eof_desc.handle, "exact-hit-", exact_cap);
        defer alloc.free(eof_query);
        try std.testing.expect(eof_query.len <= exact_cap);
        try std.testing.expect(std.mem.find(u8, eof_query, "stopped at") == null);
    }

    // (5) Parent arena allocator does not retain per-block scratch across many
    // non-matching lines that require terminal-safe encoding.
    {
        const capture = try Capture.createEphemeral(arena, 0, &store);
        const ansi_line = "\x1b[31m" ++ text_utils.repeat("z", 16 * 1024) ++ "\n";
        for (0..200) |_| try capture.appendAcceptedRequired(arena, .stdout, ansi_line);
        try capture.appendAcceptedRequired(arena, .stdout, "late-needle\n");
        const descriptor = (try capture.retainRequired(arena)) orelse
            return error.TestExpectedReplay;
        defer capture.releaseRetained(arena);

        var parent_arena = std.heap.ArenaAllocator.init(alloc);
        defer parent_arena.deinit();
        const query = try searchAgentQueryEphemeral(
            parent_arena.allocator(),
            &store,
            descriptor.handle,
            "late-needle",
            64 * 1024,
        );
        try std.testing.expect(std.mem.find(u8, query, "late-needle") != null);
        try std.testing.expect(parent_arena.queryCapacity() < 1024 * 1024);
    }
}

test "ephemeral replay sync is a no-op" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    // An invalid descriptor would fail fsync if `.ephemeral` still called it.
    var file: ReplayFile = .{ .ephemeral = .{ .handle = -1, .flags = .{ .nonblocking = false } } };
    try file.sync();
}

test "ephemeral replay spool resolves absolute TMPDIR and falls back to /tmp only when allowed" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const previous_env = io_mod.environMap();
    defer if (previous_env) |prev| io_mod.setEnvironMap(prev) else io_mod.resetEnvironForTest();

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    try std.testing.expectEqualStrings("/tmp", resolveSpoolTempDir());

    try env.put("TMPDIR", "");
    try std.testing.expectEqualStrings("/tmp", resolveSpoolTempDir());

    try env.put("TMPDIR", "relative-tmp");
    try std.testing.expectEqualStrings("/tmp", resolveSpoolTempDir());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs_tmp = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(abs_tmp);
    try env.put("TMPDIR", abs_tmp);
    try std.testing.expectEqualStrings(abs_tmp, resolveSpoolTempDir());

    var configured = EphemeralStore.init(alloc);
    defer configured.deinit();
    try std.testing.expect(configured.temp_dir == null);
    try std.testing.expect(configured.fallback_to_tmp);

    // Pre-creating the target temp name proves `TMPDIR` itself is resolved at runtime.
    const stem = "fx-replay-tmpdir-probe";
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "." ++ stem ++ ".tmp", .data = "" });
    try std.testing.expectError(
        error.ReplayNameCollision,
        createSpoolWithStem(alloc, .{ .ephemeral = &configured }, stem),
    );

    const missing_dir = try std.Io.Dir.path.join(alloc, &.{ abs_tmp, "missing-spool-dir" });
    defer alloc.free(missing_dir);
    try env.put("TMPDIR", missing_dir);

    var fallback_store = EphemeralStore.init(alloc);
    defer fallback_store.deinit();
    const fallback_stem = try randomReplayStem(alloc);
    defer alloc.free(fallback_stem);
    var spool = try createSpoolWithStem(alloc, .{ .ephemeral = &fallback_store }, fallback_stem);
    defer {
        spool.file.deinit();
        alloc.free(spool.handle);
    }

    var strict_store = EphemeralStore.initForTesting(alloc, missing_dir);
    defer strict_store.deinit();
    try std.testing.expect(!strict_store.fallback_to_tmp);
    try std.testing.expectError(
        error.EphemeralReplayUnavailable,
        createSpoolWithStem(alloc, .{ .ephemeral = &strict_store }, "fx-replay-strict-fail"),
    );
}

test "w11 command_replay page clamps wrapper, coalesces same stream, and separates stderr" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (1) Coalescing adjacent stdout chunks/lines while keeping stderr separate.
    const mix = try Capture.createEphemeral(arena, 0, &store);
    try mix.appendAcceptedRequired(arena, .stdout, "line1\n");
    try mix.appendAcceptedRequired(arena, .stdout, "line2\nline3\n");
    try mix.appendAcceptedRequired(arena, .stderr, "err1\nerr2\n");
    try mix.appendAcceptedRequired(arena, .stdout, "line4\n");
    const mix_desc = (try mix.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer mix.releaseRetained(arena);

    const mix_page = try readAgentPageEphemeralWithCap(alloc, &store, mix_desc.handle, 1, 4096, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(mix_page);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, mix_page, "[stdout]"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, mix_page, "[/stdout]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, mix_page, "[stderr]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, mix_page, "[/stderr]"));
    try std.testing.expect(std.mem.find(u8, mix_page, "[stdout]\nline1\nline2\nline3\n\n[/stdout]\n") != null);
    try std.testing.expect(std.mem.find(u8, mix_page, "[stderr]\nerr1\nerr2\n\n[/stderr]\n") != null);

    // (2) Wrapper-aware clamp at 64 KiB + huge query echo bound.
    const big = try Capture.createEphemeral(arena, 0, &store);
    const body = try arena.alloc(u8, tool_result_limits.default_max_tool_result_bytes + 4096);
    @memset(body, 'b');
    try big.appendAcceptedRequired(arena, .stdout, body);
    const big_desc = (try big.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer big.releaseRetained(arena);

    const big_page = try readAgentPageEphemeralWithCap(alloc, &store, big_desc.handle, 1, tool_result_limits.default_max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(big_page);
    try std.testing.expect(big_page.len <= tool_result_limits.default_max_tool_result_bytes);
    try std.testing.expect(big_page.len > tool_result_limits.default_max_tool_result_bytes - 512);
    try std.testing.expect(std.mem.endsWith(u8, big_page, "</command_output>"));

    const huge_query = try arena.alloc(u8, tool_result_limits.default_max_tool_result_bytes);
    @memset(huge_query, 'b');
    const huge_out = try searchAgentQueryEphemeral(alloc, &store, big_desc.handle, huge_query, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(huge_out);
    try std.testing.expect(huge_out.len <= tool_result_limits.default_max_tool_result_bytes);
    try std.testing.expect(std.mem.endsWith(u8, huge_out, "</command_output_query>"));
}

test "w11 command_replay query caps single long line around match" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const needle = "REPLAY_DEEP_NEEDLE";
    const line = text_utils.repeat("p", 30_000) ++ needle ++ text_utils.repeat("q", 30_000) ++ "\n";
    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, line);
    const desc = (try capture.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const queried = try searchAgentQueryEphemeral(alloc, &store, desc.handle, needle, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(queried);
    try std.testing.expect(std.unicode.utf8ValidateSlice(queried));
    try std.testing.expect(queried.len <= 2500);
    try std.testing.expect(std.mem.find(u8, queried, "[stdout]\n...") != null);
    try std.testing.expect(std.mem.find(u8, queried, "...\n[/stdout]\n") != null);
    try std.testing.expect(std.mem.find(u8, queried, text_utils.repeat("p", 100) ++ needle ++ text_utils.repeat("q", 100)) != null);
    try std.testing.expect(std.mem.find(u8, queried, "stopped at") == null);
}

const ParsedReplayPageForTest = struct {
    start_byte: usize,
    end_byte: usize,
    total_bytes: usize,
    body: []const u8,
};

fn parseReplayPageForTest(page: []const u8) !ParsedReplayPageForTest {
    const start_tag = " start_byte=\"";
    const end_tag = "\" end_byte=\"";
    const total_tag = "\" total_bytes=\"";
    const header_end_tag = "\">\n";
    const s_pos = (std.mem.find(u8, page, start_tag) orelse return error.TestExpectedReplay) + start_tag.len;
    const e_tag_pos = std.mem.findPos(u8, page, s_pos, end_tag) orelse return error.TestExpectedReplay;
    const e_pos = e_tag_pos + end_tag.len;
    const t_tag_pos = std.mem.findPos(u8, page, e_pos, total_tag) orelse return error.TestExpectedReplay;
    const t_pos = t_tag_pos + total_tag.len;
    const h_end = std.mem.findPos(u8, page, t_pos, header_end_tag) orelse return error.TestExpectedReplay;
    const body_start = h_end + header_end_tag.len;
    if (!std.mem.endsWith(u8, page, page_footer)) return error.TestExpectedReplay;
    return .{
        .start_byte = try std.fmt.parseInt(usize, page[s_pos..e_tag_pos], 10),
        .end_byte = try std.fmt.parseInt(usize, page[e_pos..t_tag_pos], 10),
        .total_bytes = try std.fmt.parseInt(usize, page[t_pos..h_end], 10),
        .body = page[body_start .. page.len - page_footer.len],
    };
}

const EscapeSpanForTest = struct { start: usize, end: usize };

fn expectTerminalSafePreservingWhitespaceForTest(alloc: Allocator, text: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text) |b| {
        if (b == '\n' or b == '\r' or b == '\t') continue;
        try std.testing.expect(b >= 0x20 and b != 0x7f);
    }
    const max_len = std.math.mul(usize, text.len, 12) catch return error.OutOfMemory;
    var reencoded = try text_utils.encodeTerminalSafePreservingWhitespace(alloc, text, max_len);
    defer reencoded.deinit(alloc);
    try std.testing.expect(!reencoded.truncated);
    try std.testing.expectEqualStrings(text, reencoded.bytes);
}

fn expectOutsideEscapeSpansForTest(spans: []const EscapeSpanForTest, pos: usize) !void {
    for (spans) |span| {
        try std.testing.expect(!(span.start < pos and pos < span.end));
    }
}

fn appendOracleEncodedForTest(
    alloc: Allocator,
    scratch: Allocator,
    raw: []const u8,
    projected: *std.ArrayList(u8),
    spans: *std.ArrayList(EscapeSpanForTest),
) !void {
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == '\n' or b == '\r' or b == '\t') {
            try projected.append(alloc, b);
            i += 1;
            continue;
        }
        if (b < 0x80) {
            var enc = try text_utils.encodeTerminalSafePreservingWhitespace(scratch, raw[i .. i + 1], 12);
            defer enc.deinit(scratch);
            const start = projected.items.len;
            try projected.appendSlice(alloc, enc.bytes);
            if (enc.bytes.len > 1) try spans.append(alloc, .{ .start = start, .end = projected.items.len });
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
        const valid_seq = i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len]);
        const step: usize = if (valid_seq) seq_len else 1;
        var enc = try text_utils.encodeTerminalSafePreservingWhitespace(scratch, raw[i .. i + step], 12);
        defer enc.deinit(scratch);
        const start = projected.items.len;
        try projected.appendSlice(alloc, enc.bytes);
        if (!std.mem.eql(u8, enc.bytes, raw[i .. i + step])) {
            try spans.append(alloc, .{ .start = start, .end = projected.items.len });
        }
        i += step;
    }
}

test "command replay whitespace: preserves CR LF TAB, escapes controls, and snaps page cuts outside escapes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = "a\nb\rc\td\x00\x07\x1b[31m\x7f\xc2\x9b\u{202e}\u{e0041}\xff\u{2603}\u{1f600}\n";
    const expected_body = "a\nb\rc\td\\x00\\x07\\x1b[31m\\x7f\\u{009b}\\u{202e}\\u{e0041}\\xff\u{2603}\u{1f600}\n";
    const expected_full = "[stdout]\n" ++ expected_body ++ "\n[/stdout]\n";

    const capture = try Capture.createEphemeral(arena, 0, &store);
    try capture.appendAcceptedRequired(arena, .stdout, raw);
    const desc = (try capture.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const full_page = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, 1, 4096, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(full_page);
    const full = try parseReplayPageForTest(full_page);
    try std.testing.expectEqualStrings(expected_full, full.body);
    try std.testing.expect(std.mem.find(u8, full_page, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, full_page, "\\x09") == null);
    try std.testing.expect(std.mem.find(u8, full_page, "\\x0d") == null);

    const queried = try searchAgentQueryEphemeral(alloc, &store, desc.handle, "[31m", 4096);
    defer alloc.free(queried);
    try std.testing.expect(std.mem.find(
        u8,
        queried,
        "[stdout]\nb\rc\td\\x00\\x07\\x1b[31m\\x7f\\u{009b}\\u{202e}\\u{e0041}\\xff\u{2603}\u{1f600}\n\n[/stdout]\n",
    ) != null);
    try std.testing.expect(std.mem.find(u8, queried, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, queried, "\\x09") == null);
    try std.testing.expect(std.mem.find(u8, queried, "\\x0d") == null);

    for ([_][]const u8{ "\\x1b", "\\u{202e}", "\\u{e0041}" }) |needle| {
        const pos = std.mem.find(u8, expected_full, needle) orelse return error.TestExpectedReplay;
        for (1..needle.len) |offset| {
            const start_mid = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, pos + offset + 1, 128, tool_result_limits.default_max_tool_result_bytes);
            defer alloc.free(start_mid);
            const parsed_start = try parseReplayPageForTest(start_mid);
            try std.testing.expectEqual(pos + needle.len + 1, parsed_start.start_byte);
            try std.testing.expectEqualStrings(expected_full[pos + needle.len ..], parsed_start.body);

            const end_mid = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, 1, pos + offset, tool_result_limits.default_max_tool_result_bytes);
            defer alloc.free(end_mid);
            const parsed_end = try parseReplayPageForTest(end_mid);
            try std.testing.expectEqual(@as(usize, 1), parsed_end.start_byte);
            try std.testing.expectEqual(pos, parsed_end.end_byte);
            try std.testing.expectEqualStrings(expected_full[0..pos], parsed_end.body);

            const tiny = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, pos + 1, offset, tool_result_limits.default_max_tool_result_bytes);
            defer alloc.free(tiny);
            const parsed_tiny = try parseReplayPageForTest(tiny);
            try std.testing.expectEqual(pos + 1, parsed_tiny.start_byte);
            try std.testing.expectEqual(pos, parsed_tiny.end_byte);
            try std.testing.expectEqual(@as(usize, 0), parsed_tiny.body.len);
        }
    }

    // Exercise the wrapper-budget clamp loop in readAgentPage with 4-digit start/end/total
    // offsets so PageCollector collects the entire escape and the post-loop clamp cuts inside it.
    const cap_raw = text_utils.repeat("p", 1100) ++ "\x1b" ++ text_utils.repeat("q", 20) ++ "\u{202e}" ++ text_utils.repeat("r", 200);
    const cap_expected = "[stdout]\n" ++ text_utils.repeat("p", 1100) ++ "\\x1b" ++ text_utils.repeat("q", 20) ++ "\\u{202e}" ++ text_utils.repeat("r", 200) ++ "\n[/stdout]\n";
    const cap_capture = try Capture.createEphemeral(arena, 0, &store);
    try cap_capture.appendAcceptedRequired(arena, .stdout, cap_raw);
    const cap_desc = (try cap_capture.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer cap_capture.releaseRetained(arena);

    const req_start_0: usize = 1000;
    const req_start_1: usize = req_start_0 + 1;
    for ([_][]const u8{ "\\x1b", "\\u{202e}" }) |needle| {
        const esc_pos = std.mem.find(u8, cap_expected, needle) orelse return error.TestExpectedReplay;
        const esc_rel = esc_pos - req_start_0;
        for (1..needle.len) |offset| {
            const target_len = esc_rel + offset;
            const exact_wrapper = pageWrapperBytes(cap_desc.handle.len, req_start_1, req_start_0 + target_len, cap_expected.len);
            const max_bytes = exact_wrapper + target_len;
            const loose_budget = max_bytes - pageWrapperBytes(cap_desc.handle.len, 1, 1, 1);
            try std.testing.expect(loose_budget >= esc_rel + needle.len);

            const clamped = try readAgentPageEphemeralWithCap(alloc, &store, cap_desc.handle, req_start_1, 4096, max_bytes);
            defer alloc.free(clamped);
            try std.testing.expect(clamped.len <= max_bytes);
            const parsed = try parseReplayPageForTest(clamped);
            try std.testing.expectEqual(req_start_1, parsed.start_byte);
            try std.testing.expectEqual(esc_pos, parsed.end_byte);
            try std.testing.expectEqualStrings(cap_expected[req_start_0..esc_pos], parsed.body);
        }
    }
}

test "command replay whitespace: reads raw FXRPLY01 file contiguously and clamps stale offsets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const out_payload = "row1\n\tcol2\r\n\x1b[32mok\x1b[0m\u{202e}\u{2603}\n";
    const err_payload = "err\t\x07line\n";
    var raw_file: std.ArrayList(u8) = .empty;
    defer raw_file.deinit(alloc);
    try raw_file.appendSlice(alloc, replay_magic);
    for ([_]struct { stream: u8, data: []const u8 }{
        .{ .stream = 0, .data = out_payload },
        .{ .stream = 1, .data = err_payload },
    }) |frame| {
        try raw_file.append(alloc, frame.stream);
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, frame.data.len, .little);
        try raw_file.appendSlice(alloc, &len_buf);
        try raw_file.appendSlice(alloc, frame.data);
    }

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(raw_file.items, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const handle = try fmt_rt.allocPrint(alloc, "fx-command-replay-0-{s}.bin", .{hex});
    defer alloc.free(handle);

    var file = try capability.createExclusiveFile(alloc, .command_artifacts, handle);
    defer file.deinit();
    try file.writeAll(raw_file.items);
    try file.sync();

    const expected = "[stdout]\nrow1\n\tcol2\r\n\\x1b[32mok\\x1b[0m\\u{202e}\u{2603}\n\n[/stdout]\n[stderr]\nerr\t\\x07line\n\n[/stderr]\n";
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    var cursor: usize = 1;
    var steps: usize = 0;
    while (cursor <= expected.len) : (steps += 1) {
        try std.testing.expect(steps < 64);
        const page = try readAgentPageManagedWithCap(alloc, &capability, handle, cursor, 13, tool_result_limits.default_max_tool_result_bytes);
        defer alloc.free(page);
        const parsed = try parseReplayPageForTest(page);
        try std.testing.expectEqual(expected.len, parsed.total_bytes);
        try std.testing.expectEqual(cursor, parsed.start_byte);
        try std.testing.expect(parsed.end_byte >= cursor);
        try joined.appendSlice(alloc, parsed.body);
        cursor = parsed.end_byte + 1;
    }
    try std.testing.expectEqualStrings(expected, joined.items);

    const bidi_pos = std.mem.find(u8, expected, "\\u{202e}") orelse return error.TestExpectedReplay;
    const mid = try readAgentPageManagedWithCap(alloc, &capability, handle, bidi_pos + 4, 128, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(mid);
    const parsed_mid = try parseReplayPageForTest(mid);
    try std.testing.expectEqual(bidi_pos + 9, parsed_mid.start_byte);
    try std.testing.expectEqualStrings(expected[bidi_pos + 8 ..], parsed_mid.body);

    const stale = try readAgentPageManagedWithCap(alloc, &capability, handle, expected.len + 50, 64, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(stale);
    const parsed_stale = try parseReplayPageForTest(stale);
    try std.testing.expectEqual(expected.len + 1, parsed_stale.start_byte);
    try std.testing.expectEqual(expected.len, parsed_stale.end_byte);
    try std.testing.expectEqual(@as(usize, 0), parsed_stale.body.len);
}

test "command replay whitespace: fixed-seed fuzz paging keeps UTF-8, terminal safety, contiguity, and escape boundaries" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x4c29a7d3);
    const rng = prng.random();
    const pool = [_][]const u8{
        "a",         "b",         "0",        "[",        "]",
        "x",         "u",         "{",        "}",        "\\",
        "\n",        "\r",        "\t",       "\x00",     "\x01",
        "\x07",      "\x08",      "\x0b",     "\x0c",     "\x1b",
        "\x1f",      "\x7f",      "\xc2\x80", "\xc2\x9b", "\xc2\x9d",
        "\u{061c}",  "\u{200b}",  "\u{202e}", "\u{2066}", "\u{feff}",
        "\u{e0041}", "\u{e0100}", "\u{00e9}", "\u{2603}", "\u{1f600}",
        "\x80",      "\xc3",      "\xe2\x98", "\xf0\x9f", "\xfe",
        "\xff",
    };

    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();

    // (1) Fast in-memory PageCollector sweeps across randomized payloads and frame splits.
    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(alloc);
    var projected: std.ArrayList(u8) = .empty;
    defer projected.deinit(alloc);
    var spans: std.ArrayList(EscapeSpanForTest) = .empty;
    defer spans.deinit(alloc);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    var splits: [8]usize = undefined;

    for (0..400) |_| {
        _ = scratch_arena.reset(.retain_capacity);
        const scratch = scratch_arena.allocator();
        raw_buf.clearRetainingCapacity();
        projected.clearRetainingCapacity();
        spans.clearRetainingCapacity();

        const token_count = rng.intRangeAtMost(usize, 1, 96);
        for (0..token_count) |_| {
            try raw_buf.appendSlice(alloc, pool[rng.uintLessThan(usize, pool.len)]);
        }
        const chunk_count = rng.intRangeAtMost(usize, 1, 6);
        splits[0] = 0;
        for (1..chunk_count) |k| splits[k] = rng.intRangeAtMost(usize, splits[k - 1], raw_buf.items.len);
        splits[chunk_count] = raw_buf.items.len;

        var pending: [3]u8 = undefined;
        var pending_len: usize = 0;
        for (0..chunk_count) |k| {
            const slice = raw_buf.items[splits[k]..splits[k + 1]];
            if (slice.len == 0) continue;
            const combined = try scratch.alloc(u8, pending_len + slice.len);
            @memcpy(combined[0..pending_len], pending[0..pending_len]);
            @memcpy(combined[pending_len..], slice);
            const tail = trailingIncompleteUtf8Len(combined);
            try appendOracleEncodedForTest(alloc, scratch, combined[0 .. combined.len - tail], &projected, &spans);
            @memcpy(pending[0..tail], combined[combined.len - tail ..]);
            pending_len = tail;
        }
        if (pending_len > 0) {
            try appendOracleEncodedForTest(alloc, scratch, pending[0..pending_len], &projected, &spans);
        }
        try expectTerminalSafePreservingWhitespaceForTest(scratch, projected.items);

        const runCollector = struct {
            fn call(
                a: Allocator,
                s: Allocator,
                data: []const u8,
                cuts: []const usize,
                req_start: usize,
                lim: usize,
            ) !struct { start: usize, bytes: []u8 } {
                var c: PageCollector = .{ .requested_start = req_start, .limit = lim };
                defer c.deinit(a);
                var pend: [3]u8 = undefined;
                var plen: usize = 0;
                for (0..cuts.len - 1) |k| {
                    const part = data[cuts[k]..cuts[k + 1]];
                    if (part.len == 0) continue;
                    const comb = try s.alloc(u8, plen + part.len);
                    @memcpy(comb[0..plen], pend[0..plen]);
                    @memcpy(comb[plen..], part);
                    const tail = trailingIncompleteUtf8Len(comb);
                    try c.pushEncoded(a, s, comb[0 .. comb.len - tail]);
                    @memcpy(pend[0..tail], comb[comb.len - tail ..]);
                    plen = tail;
                }
                if (plen > 0) try c.pushEncoded(a, s, pend[0..plen]);
                return .{
                    .start = c.page_start orelse @min(req_start, c.projected_offset),
                    .bytes = try c.page.toOwnedSlice(a),
                };
            }
        }.call;

        joined.clearRetainingCapacity();
        var cursor: usize = 0;
        var steps: usize = 0;
        while (cursor < projected.items.len) : (steps += 1) {
            try std.testing.expect(steps <= projected.items.len + 1);
            const lim = rng.intRangeAtMost(usize, 12, 96);
            const res = try runCollector(alloc, scratch, raw_buf.items, splits[0 .. chunk_count + 1], cursor, lim);
            defer alloc.free(res.bytes);
            try std.testing.expect(res.bytes.len <= lim);
            try std.testing.expect(res.bytes.len > 0);
            try std.testing.expectEqual(cursor, res.start);
            try std.testing.expect(std.unicode.utf8ValidateSlice(res.bytes));
            try expectOutsideEscapeSpansForTest(spans.items, res.start);
            try expectOutsideEscapeSpansForTest(spans.items, res.start + res.bytes.len);
            try joined.appendSlice(alloc, res.bytes);
            cursor = res.start + res.bytes.len;
        }
        try std.testing.expectEqualStrings(projected.items, joined.items);

        for (0..24) |q| {
            const req_start = rng.intRangeAtMost(usize, 0, projected.items.len + 16);
            const lim: usize = if (q < 12) rng.intRangeAtMost(usize, 1, 15) else rng.intRangeAtMost(usize, 16, 128);
            const res = try runCollector(alloc, scratch, raw_buf.items, splits[0 .. chunk_count + 1], req_start, lim);
            defer alloc.free(res.bytes);
            try std.testing.expect(res.bytes.len <= lim);
            try std.testing.expect(std.unicode.utf8ValidateSlice(res.bytes));
            try expectOutsideEscapeSpansForTest(spans.items, res.start);
            try expectOutsideEscapeSpansForTest(spans.items, res.start + res.bytes.len);
            try std.testing.expectEqualStrings(projected.items[res.start .. res.start + res.bytes.len], res.bytes);
        }
    }

    // (2) Full EphemeralStore + readAgentPageEphemeralWithCap runs covering multi-stream frames and wrapper caps.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var cap_arena = std.heap.ArenaAllocator.init(alloc);
    defer cap_arena.deinit();

    for (0..12) |_| {
        _ = scratch_arena.reset(.retain_capacity);
        const scratch = scratch_arena.allocator();
        const carena = cap_arena.allocator();
        projected.clearRetainingCapacity();
        spans.clearRetainingCapacity();

        const capture = try Capture.createEphemeral(carena, 0, &store);
        const frame_count = rng.intRangeAtMost(usize, 2, 8);
        var open_stream: ?Stream = null;
        var pending: [3]u8 = undefined;
        var pending_len: usize = 0;
        for (0..frame_count) |_| {
            const stream: Stream = if (rng.boolean()) .stdout else .stderr;
            raw_buf.clearRetainingCapacity();
            const n = rng.intRangeAtMost(usize, 20, 120);
            for (0..n) |_| try raw_buf.appendSlice(alloc, pool[rng.uintLessThan(usize, pool.len)]);
            try capture.appendAcceptedRequired(carena, stream, raw_buf.items);

            if (open_stream) |cur| {
                if (cur != stream) {
                    if (pending_len > 0) {
                        try appendOracleEncodedForTest(alloc, scratch, pending[0..pending_len], &projected, &spans);
                        pending_len = 0;
                    }
                    try projected.appendSlice(alloc, streamCloseTag(cur));
                    open_stream = null;
                }
            }
            if (open_stream == null) {
                try projected.appendSlice(alloc, streamOpenTag(stream));
                open_stream = stream;
            }
            const comb = try scratch.alloc(u8, pending_len + raw_buf.items.len);
            @memcpy(comb[0..pending_len], pending[0..pending_len]);
            @memcpy(comb[pending_len..], raw_buf.items);
            const tail = trailingIncompleteUtf8Len(comb);
            try appendOracleEncodedForTest(alloc, scratch, comb[0 .. comb.len - tail], &projected, &spans);
            @memcpy(pending[0..tail], comb[comb.len - tail ..]);
            pending_len = tail;
        }
        if (open_stream) |cur| {
            if (pending_len > 0) try appendOracleEncodedForTest(alloc, scratch, pending[0..pending_len], &projected, &spans);
            try projected.appendSlice(alloc, streamCloseTag(cur));
        }

        const desc = (try capture.retainRequired(carena)) orelse return error.TestExpectedReplay;
        defer capture.releaseRetained(carena);

        const single = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, 1, tool_result_limits.default_max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
        defer alloc.free(single);
        const parsed_single = try parseReplayPageForTest(single);
        try std.testing.expectEqualStrings(projected.items, parsed_single.body);
        try expectTerminalSafePreservingWhitespaceForTest(scratch, parsed_single.body);

        joined.clearRetainingCapacity();
        var cursor: usize = 1;
        while (cursor <= projected.items.len) {
            const count = rng.intRangeAtMost(usize, 12, 256);
            const page = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, cursor, count, tool_result_limits.default_max_tool_result_bytes);
            defer alloc.free(page);
            const parsed = try parseReplayPageForTest(page);
            try std.testing.expectEqual(cursor, parsed.start_byte);
            try std.testing.expect(parsed.end_byte >= cursor);
            try expectOutsideEscapeSpansForTest(spans.items, parsed.start_byte - 1);
            try expectOutsideEscapeSpansForTest(spans.items, parsed.end_byte);
            try joined.appendSlice(alloc, parsed.body);
            cursor = parsed.end_byte + 1;
        }
        try std.testing.expectEqualStrings(projected.items, joined.items);

        for (0..20) |q| {
            const req_start_1 = if (q < 8 and spans.items.len > 0) blk: {
                const sp = spans.items[rng.uintLessThan(usize, spans.items.len)];
                break :blk sp.start + rng.intRangeAtMost(usize, 1, sp.end - sp.start);
            } else rng.intRangeAtMost(usize, 1, projected.items.len + 16);
            const count = if (q < 8) rng.intRangeAtMost(usize, 1, 15) else rng.intRangeAtMost(usize, 16, 4096);
            const base_wrapper = pageWrapperBytes(desc.handle.len, req_start_1, @min(req_start_1, projected.items.len), projected.items.len);
            const max_bytes = base_wrapper + rng.intRangeAtMost(usize, 0, 96);
            const page = try readAgentPageEphemeralWithCap(alloc, &store, desc.handle, req_start_1, count, max_bytes);
            defer alloc.free(page);
            try std.testing.expect(std.unicode.utf8ValidateSlice(page));
            const parsed = try parseReplayPageForTest(page);
            const min_empty_wrapper = pageWrapperBytes(desc.handle.len, parsed.start_byte, parsed.start_byte - 1, parsed.total_bytes);
            if (max_bytes >= min_empty_wrapper) try std.testing.expect(page.len <= max_bytes);
            try expectOutsideEscapeSpansForTest(spans.items, parsed.start_byte - 1);
            try expectOutsideEscapeSpansForTest(spans.items, parsed.end_byte);
            try std.testing.expectEqualStrings(projected.items[parsed.start_byte - 1 .. parsed.end_byte], parsed.body);
        }
    }
}

test "command replay capture enforces max_bytes before buffering or spooling and stops hashing once unavailable" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const debug_trace = @import("../shared/debug_trace.zig");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root_dir);
    try tmp.dir.createDir(io_mod.getIo(), "blobs", std.Io.File.Permissions.fromMode(0o700));
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "blobs");
    defer alloc.free(blob_dir);
    try tmp.dir.createDir(io_mod.getIo(), "saved", std.Io.File.Permissions.fromMode(0o700));
    var saved_dir = try tmp.dir.openDir(io_mod.getIo(), "saved", .{ .iterate = true, .follow_symlinks = false });
    defer saved_dir.close(io_mod.getIo());
    const saved_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved_path);
    const missing_dir = try std.Io.Dir.path.join(alloc, &.{ root_dir, "missing-spool-dir" });
    defer alloc.free(missing_dir);

    // Capability cap forwarding, non-blob default, and MemoryBlobsForTesting direct enforcement.
    {
        var saved_cap = try session_child_store.SessionChildCapability.initForTesting(
            alloc,
            saved_dir,
            saved_path,
            .writable,
            .{},
        );
        defer saved_cap.deinit();
        try std.testing.expectEqual(std.math.maxInt(usize), saved_cap.maxBlobBytes());

        var raw_mem = session_child_store.MemoryBlobsForTesting.init(alloc);
        defer raw_mem.deinit();
        raw_mem.max_blob_bytes = 5;
        var raw_cap = try session_child_store.SessionChildCapability.initBlobs(alloc, raw_mem.blobs(), "", .writable);
        defer raw_cap.deinit();
        try std.testing.expectEqual(@as(usize, 5), raw_cap.maxBlobBytes());
        try std.testing.expectError(error.BlobTooLarge, raw_cap.putBlob("123456"));
        var oversized_file = try createUnlinkedFile(alloc, root_dir, "oversized-blob-direct");
        defer oversized_file.close(io_mod.getIo());
        try oversized_file.writeStreamingAll(io_mod.getIo(), "123456");
        try std.testing.expectError(error.BlobTooLarge, raw_cap.putBlobFile(oversized_file, 6));
        try std.testing.expectEqual(@as(usize, 0), raw_mem.count());
    }

    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();

    // Exact boundary (framed_bytes == max_bytes) succeeds and decodes cleanly in both buffered and streaming modes.
    for ([_]usize{ 4096, 0 }) |inline_limit| {
        _ = capture_arena.reset(.retain_capacity);
        try tmp.dir.createDir(io_mod.getIo(), "exact-case", std.Io.File.Permissions.fromMode(0o700));
        defer tmp.dir.deleteTree(io_mod.getIo(), "exact-case") catch {};
        const exact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "exact-case");
        defer alloc.free(exact_dir);

        const first = "alpha";
        const second = "beta!\n";
        const exact_framed = replay_magic.len + frame_header_bytes + first.len + frame_header_bytes + second.len;

        var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, exact_dir);
        defer memory.deinit();
        memory.max_blob_bytes = exact_framed;
        var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
        defer capability.deinit();

        const capture = try Capture.create(capture_alloc, inline_limit, &capability);
        capture.appendAccepted(capture_alloc, .stdout, first);
        capture.appendAccepted(capture_alloc, .stderr, second);
        try std.testing.expect(!capture.exceededMaxBytes());
        const retained = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
        const descriptor = switch (retained) {
            .available => |value| value,
            .unavailable => return error.TestExpectedReplay,
        };
        defer capture.releaseRetained(capture_alloc);
        try std.testing.expectEqual(exact_framed, descriptor.framed_bytes);
        try std.testing.expectEqual(@as(usize, 1), memory.puts);

        var reader = try Reader.open(alloc, &capability, descriptor);
        defer reader.deinit();
        const f1 = (try reader.next(alloc)).?;
        defer alloc.free(f1.payload);
        try std.testing.expectEqual(Stream.stdout, f1.stream);
        try std.testing.expectEqualStrings(first, f1.payload);
        const f2 = (try reader.next(alloc)).?;
        defer alloc.free(f2.payload);
        try std.testing.expectEqual(Stream.stderr, f2.stream);
        try std.testing.expectEqualStrings(second, f2.payload);
        try std.testing.expect((try reader.next(alloc)) == null);
    }

    // max_bytes + 1 in .streaming: closes spool, emits one ReplayTooLarge trace, zero BlobTooLarge, stops hashing.
    {
        _ = capture_arena.reset(.retain_capacity);
        var trace = try debug_trace.TestTraceFile.start(alloc, "streaming-cap.log", "session");
        defer trace.deinit(alloc);

        const first = "head";
        const second = "tail01";
        const first_framed = replay_magic.len + frame_header_bytes + first.len;
        const cap_bytes = first_framed + frame_header_bytes + second.len - 1;

        var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
        defer memory.deinit();
        memory.max_blob_bytes = cap_bytes;
        var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
        defer capability.deinit();

        const capture = try Capture.create(capture_alloc, 0, &capability);
        capture.appendAccepted(capture_alloc, .stdout, first);
        try std.testing.expect(capture.state == .streaming);
        try std.testing.expect(!capture.exceededMaxBytes());
        const hash_len_before = capture.content_hasher.total_len;
        const digest_before = capture.content_hasher.peek();
        try std.testing.expectEqual(@as(u64, @intCast(first_framed)), hash_len_before);

        capture.appendAccepted(capture_alloc, .stderr, second);
        try std.testing.expect(capture.state == .unavailable);
        try std.testing.expect(capture.exceededMaxBytes());
        try std.testing.expectEqual(hash_len_before, capture.content_hasher.total_len);
        try std.testing.expectEqualSlices(u8, &digest_before, &capture.content_hasher.peek());

        for (0..10) |_| {
            capture.appendAccepted(capture_alloc, .stdout, "ignored-after-unavailable");
        }
        try std.testing.expectEqual(hash_len_before, capture.content_hasher.total_len);
        try std.testing.expectEqualSlices(u8, &digest_before, &capture.content_hasher.peek());

        const retained = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
        try std.testing.expect(retained == .unavailable);
        capture.releaseRetained(capture_alloc);
        try std.testing.expectEqual(@as(usize, 0), memory.puts);
        try std.testing.expectEqual(@as(usize, 0), memory.count());

        const log = try trace.finish(alloc, 256 * 1024);
        defer alloc.free(log);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "event=command_replay_unavailable"));
        try std.testing.expect(std.mem.find(u8, log, "err=ReplayTooLarge") != null);
        try std.testing.expect(std.mem.find(u8, log, "BlobTooLarge") == null);
    }

    // Single oversized chunk in .buffered (both inline_limit < max_bytes and inline_limit > max_bytes):
    // rejects before allocating buffer or opening a spool, leaves memory.puts == 0, never touches digest.
    for ([_]usize{ 0, 1024 }) |inline_limit| {
        _ = capture_arena.reset(.retain_capacity);
        var trace = try debug_trace.TestTraceFile.start(alloc, "buffered-cap.log", "session");
        defer trace.deinit(alloc);

        const payload = "1234";
        const cap_bytes = replay_magic.len + frame_header_bytes + payload.len - 1;
        var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
        defer memory.deinit();
        memory.max_blob_bytes = cap_bytes;
        var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
        defer capability.deinit();

        const capture = try Capture.create(capture_alloc, inline_limit, &capability);
        const initial_digest = capture.content_hasher.peek();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        capture.appendAccepted(failing.allocator(), .stdout, payload);

        try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
        try std.testing.expect(capture.state == .unavailable);
        try std.testing.expect(capture.exceededMaxBytes());
        try std.testing.expectEqual(@as(u64, 0), capture.content_hasher.total_len);
        try std.testing.expectEqualSlices(u8, &initial_digest, &capture.content_hasher.peek());

        for (0..10) |_| {
            capture.appendAccepted(capture_alloc, .stderr, "trailing-after-buffered-cap");
        }
        try std.testing.expectEqual(@as(u64, 0), capture.content_hasher.total_len);
        try std.testing.expectEqualSlices(u8, &initial_digest, &capture.content_hasher.peek());

        const retained = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
        try std.testing.expect(retained == .unavailable);
        capture.releaseRetained(capture_alloc);
        try std.testing.expectEqual(@as(usize, 0), memory.puts);

        const log = try trace.finish(alloc, 256 * 1024);
        defer alloc.free(log);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "event=command_replay_unavailable"));
        try std.testing.expect(std.mem.find(u8, log, "err=ReplayTooLarge") != null);
        try std.testing.expect(std.mem.find(u8, log, "BlobTooLarge") == null);
    }

    // EphemeralStore with small max_bytes: rejects before opening spool (missing dir) and leaves files empty.
    {
        _ = capture_arena.reset(.retain_capacity);
        var trace = try debug_trace.TestTraceFile.start(alloc, "ephemeral-cap.log", "session");
        defer trace.deinit(alloc);

        var store = EphemeralStore.initForTesting(alloc, missing_dir);
        defer store.deinit();
        store.max_bytes = replay_magic.len + frame_header_bytes + 2;

        const capture = try Capture.createEphemeral(capture_alloc, 0, &store);
        capture.appendAccepted(capture_alloc, .stdout, "xyz");
        try std.testing.expect(capture.state == .unavailable);
        try std.testing.expect(capture.exceededMaxBytes());
        try std.testing.expectEqual(@as(usize, 0), store.files.count());

        const retained = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
        try std.testing.expect(retained == .unavailable);
        capture.releaseRetained(capture_alloc);
        try std.testing.expectEqual(@as(usize, 0), store.files.count());

        const log = try trace.finish(alloc, 256 * 1024);
        defer alloc.free(log);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "event=command_replay_unavailable"));
        try std.testing.expect(std.mem.find(u8, log, "err=ReplayTooLarge") != null);
        try std.testing.expect(std.mem.find(u8, log, "EphemeralReplayUnavailable") == null);
    }

    // Required capture policy returns error.CommandOutputCaptureFailed at cap and keeps digest frozen.
    {
        _ = capture_arena.reset(.retain_capacity);
        var store = EphemeralStore.initForTesting(alloc, root_dir);
        defer store.deinit();
        const first = "ok";
        const first_framed = replay_magic.len + frame_header_bytes + first.len;
        store.max_bytes = first_framed;

        const capture = try Capture.createEphemeral(capture_alloc, 0, &store);
        capture.setPolicyBeforeCapture(.required);
        try capture.appendAcceptedRequired(capture_alloc, .stdout, first);
        const digest_at_cap = capture.content_hasher.peek();
        try std.testing.expectError(
            error.CommandOutputCaptureFailed,
            capture.appendAcceptedRequired(capture_alloc, .stdout, "!"),
        );
        try std.testing.expect(capture.exceededMaxBytes());
        try std.testing.expectEqual(@as(usize, 0), store.files.count());
        try std.testing.expectError(
            error.CommandOutputCaptureFailed,
            capture.appendAcceptedRequired(capture_alloc, .stderr, "more"),
        );
        try std.testing.expectEqual(@as(u64, @intCast(first_framed)), capture.content_hasher.total_len);
        try std.testing.expectEqualSlices(u8, &digest_at_cap, &capture.content_hasher.peek());
        capture.abort(capture_alloc);
    }
}

test "command replay capture: fixed-seed fuzz keeps max_bytes, framing, cleanup, and digest invariants" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xa54f_f53a_5f1d_36f1);
    const rng = prng.random();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "blobs", std.Io.File.Permissions.fromMode(0o700));
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "blobs");
    defer alloc.free(blob_dir);
    try tmp.dir.createDir(io_mod.getIo(), "ephemeral", std.Io.File.Permissions.fromMode(0o700));
    const ephemeral_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ephemeral");
    defer alloc.free(ephemeral_dir);

    const ExpectedFrame = struct {
        stream: Stream,
        payload: []u8,
    };

    var cap_arena = std.heap.ArenaAllocator.init(alloc);
    defer cap_arena.deinit();
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    var expected_frames: std.ArrayList(ExpectedFrame) = .empty;
    defer expected_frames.deinit(alloc);

    for (0..1000) |iter| {
        _ = cap_arena.reset(.retain_capacity);
        _ = scratch_arena.reset(.retain_capacity);
        expected_frames.clearRetainingCapacity();
        const carena = cap_arena.allocator();
        const scratch = scratch_arena.allocator();

        const max_bytes = rng.intRangeAtMost(usize, 0, 2048);
        const inline_limit = rng.intRangeAtMost(usize, 0, 2048);
        const use_blobs = rng.boolean();
        const chunk_count = rng.intRangeAtMost(usize, 0, 10);

        var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
        defer {
            for (memory.bodies.keys()) |hash| {
                const file_path = std.Io.Dir.path.join(alloc, &.{ blob_dir, hash }) catch continue;
                defer alloc.free(file_path);
                std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), file_path) catch {};
            }
            memory.deinit();
        }
        memory.max_blob_bytes = max_bytes;
        var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
        defer capability.deinit();

        var store = EphemeralStore.initForTesting(alloc, ephemeral_dir);
        defer store.deinit();
        store.max_bytes = max_bytes;

        const capture = if (use_blobs)
            try Capture.create(carena, inline_limit, &capability)
        else
            try Capture.createEphemeral(carena, inline_limit, &store);

        var total_framed: usize = 0;
        var overflowed = false;
        var frozen_hash_len: u64 = 0;
        var frozen_digest: [Sha256.digest_length]u8 = undefined;

        for (0..chunk_count) |c| {
            const stream: Stream = if (rng.boolean()) .stdout else .stderr;
            const len: usize = if (c == 0 and iter % 16 == 0 and max_bytes > replay_magic.len + frame_header_bytes)
                max_bytes - replay_magic.len - frame_header_bytes
            else if (c == 0 and iter % 16 == 8 and max_bytes > replay_magic.len + frame_header_bytes)
                max_bytes - replay_magic.len - frame_header_bytes + 1
            else if (rng.uintLessThan(u8, 8) == 0)
                0
            else if (rng.uintLessThan(u8, 4) == 0)
                rng.intRangeAtMost(usize, 1, 2048)
            else
                rng.intRangeAtMost(usize, 1, 256);

            const payload = try scratch.alloc(u8, len);
            rng.bytes(payload);

            if (len == 0) {
                const before_len = capture.content_hasher.total_len;
                capture.appendAccepted(carena, stream, payload);
                try std.testing.expectEqual(before_len, capture.content_hasher.total_len);
                continue;
            }

            const base = if (total_framed == 0) replay_magic.len else total_framed;
            const next_framed = base + frame_header_bytes + len;
            const will_overflow = !overflowed and next_framed > max_bytes;
            if (will_overflow) {
                frozen_hash_len = capture.content_hasher.total_len;
                frozen_digest = capture.content_hasher.peek();
            }

            capture.appendAccepted(carena, stream, payload);

            if (will_overflow) {
                overflowed = true;
                try std.testing.expect(capture.exceededMaxBytes());
                try std.testing.expectEqual(frozen_hash_len, capture.content_hasher.total_len);
                try std.testing.expectEqualSlices(u8, &frozen_digest, &capture.content_hasher.peek());
            } else if (overflowed) {
                try std.testing.expectEqual(frozen_hash_len, capture.content_hasher.total_len);
                try std.testing.expectEqualSlices(u8, &frozen_digest, &capture.content_hasher.peek());
            } else {
                try std.testing.expect(!capture.exceededMaxBytes());
                try std.testing.expectEqual(@as(u64, @intCast(next_framed)), capture.content_hasher.total_len);
                try expected_frames.append(alloc, .{ .stream = stream, .payload = payload });
            }
            total_framed = next_framed;
        }

        if (total_framed == 0) {
            try std.testing.expect(!capture.exceededMaxBytes());
            try std.testing.expect(capture.retain(carena) == null);
            try std.testing.expectEqual(@as(usize, 0), memory.puts);
            try std.testing.expectEqual(@as(usize, 0), store.files.count());
        } else if (overflowed) {
            try std.testing.expect(capture.exceededMaxBytes());
            const retained = capture.retain(carena) orelse return error.TestExpectedReplay;
            try std.testing.expect(retained == .unavailable);
            capture.releaseRetained(carena);
            try std.testing.expectEqual(@as(usize, 0), memory.puts);
            try std.testing.expectEqual(@as(usize, 0), store.files.count());
            try std.testing.expectEqual(frozen_hash_len, capture.content_hasher.total_len);
            try std.testing.expectEqualSlices(u8, &frozen_digest, &capture.content_hasher.peek());
        } else {
            try std.testing.expect(!capture.exceededMaxBytes());
            const retained = capture.retain(carena) orelse return error.TestExpectedReplay;
            const descriptor = switch (retained) {
                .available => |value| value,
                .unavailable => return error.TestExpectedReplay,
            };
            defer capture.releaseRetained(carena);
            try std.testing.expectEqual(total_framed, descriptor.framed_bytes);
            if (use_blobs) {
                try std.testing.expectEqual(@as(usize, 1), memory.puts);
            }
            var reader = if (use_blobs)
                try Reader.open(alloc, &capability, descriptor)
            else
                try Reader.openEphemeralHandle(alloc, &store, descriptor.handle);
            defer reader.deinit();
            for (expected_frames.items) |expected| {
                const actual = (try reader.next(alloc)).?;
                defer alloc.free(actual.payload);
                try std.testing.expectEqual(expected.stream, actual.stream);
                try std.testing.expectEqualSlices(u8, expected.payload, actual.payload);
            }
            try std.testing.expect((try reader.next(alloc)) == null);
            if (!use_blobs) {
                store.delete(descriptor.handle);
                try std.testing.expectEqual(@as(usize, 0), store.files.count());
            }
        }
    }
}
