const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const HostName = std.Io.net.HostName;
const IpAddress = std.Io.net.IpAddress;

// libfx sends network requests through its host, not the CLI's resolver.
pub const supported = builtin.target.os.tag == .linux and !@import("build_options").libfx_kernel;
pub const prefix = "/data/data/com.termux/files/usr";

const Queue = std.Io.Queue(HostName.LookupResult);
const resolver_path = "/dev/socket/dnsproxyd";
const lookup_timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

pub fn active() bool {
    return supported and isPrefix(io_mod.getenv("PREFIX"));
}

fn isPrefix(value: ?[]const u8) bool {
    return std.mem.eql(u8, value orelse return false, prefix);
}

fn useAndroid(value: ?[]const u8, host: []const u8) bool {
    if (!isPrefix(value)) return false;
    _ = IpAddress.parse(host, 0) catch return true;
    return false;
}

/// A Linux binary in Termux cannot call Android's libc. Ask its resolver
/// instead of sending DNS packets outside the phone's network policy.
pub fn lookup(io: std.Io, host: HostName, queue: *Queue, options: HostName.LookupOptions) HostName.LookupError!void {
    if (useAndroid(io_mod.getenv("PREFIX"), host.bytes)) {
        // A Linux userland running under Termux may have its own resolver.
        std.Io.Dir.accessAbsolute(io, "/etc/resolv.conf", .{ .read = true }) catch |err| switch (err) {
            error.FileNotFound, error.PermissionDenied, error.AccessDenied => return resolve(io, host, queue, options, resolver_path, lookup_timeout),
            error.Canceled => {
                queue.close(io);
                return error.Canceled;
            },
            else => return io.vtable.netLookup(io.userdata, host, queue, options),
        };
    }
    return io.vtable.netLookup(io.userdata, host, queue, options);
}

const Answers = struct {
    // web_fetch drains a 64-entry queue only after lookup returns.
    items: [64]HostName.LookupResult = undefined,
    len: usize = 0,
};

fn resolve(io: std.Io, host: HostName, queue: *Queue, options: HostName.LookupOptions, path: []const u8, timeout: std.Io.Timeout) HostName.LookupError!void {
    defer queue.close(io);
    HostName.validate(host.bytes) catch return error.UnknownHostName;
    var done: std.Io.Event = .unset;
    var task = io.concurrent(query, .{ io, host, options, path, &done }) catch return error.SystemResources;
    done.waitTimeout(io, timeout) catch |err| {
        // The wait already failed. Join the lookup before releasing its buffers.
        _ = task.cancel(io) catch {};
        return switch (err) {
            error.Canceled => error.Canceled,
            error.Timeout => error.NameServerFailure,
        };
    };
    const answers = try task.await(io);
    queue.putAll(io, answers.items[0..answers.len]) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => return,
    };
}

fn query(io: std.Io, host: HostName, options: HostName.LookupOptions, path: []const u8, done: *std.Io.Event) HostName.LookupError!Answers {
    defer done.set(io);
    const address = std.Io.net.UnixAddress.init(path) catch return error.NameServerFailure;
    const stream = address.connect(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.NameServerFailure,
    };
    defer stream.close(io);
    var buf: [512]u8 = undefined;
    var writer = stream.writer(io, &buf);
    writeRequest(&writer.interface, host, options) catch {
        if (writer.err) |err| if (err == error.Canceled) return error.Canceled;
        return error.NameServerFailure;
    };
    var reader = stream.reader(io, &buf);
    return readReply(&reader.interface, options) catch |err| {
        if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
        return err;
    };
}

const inet = 2;
const inet6 = 10;

fn writeRequest(writer: *std.Io.Writer, host: HostName, options: HostName.LookupOptions) !void {
    const family: u8 = if (options.family) |requested| switch (requested) {
        .ip4 => inet,
        .ip6 => inet6,
    } else 0;
    // No service, TCP stream, default network. The caller supplies the port.
    const flags: u8 = if (options.canonical_name_buffer != null) 2 else 0;
    try fmt_rt.print(writer, "getaddrinfo {s} ^ {d} {d} 1 6 0\x00", .{ host.bytes, flags, family });
    try writer.flush();
}

const success = "222\x00";
const ReplyError = error{ NameServerFailure, NoAddressReturned };

fn readReply(reader: *std.Io.Reader, options: HostName.LookupOptions) ReplyError!Answers {
    var status: [4]u8 = undefined;
    reader.readSliceAll(&status) catch return error.NameServerFailure;
    if (!std.mem.eql(u8, &status, success)) return error.NameServerFailure;

    var answers: Answers = .{};
    while (true) {
        const more = try word(reader);
        if (more == 0) break;
        if (more != 1 or answers.len == answers.items.len) return error.NameServerFailure;
        const address = try readAddress(reader, options.port);
        if (options.family) |family| if (address != family) return error.NameServerFailure;
        answers.items[answers.len] = .{ .address = address };
        answers.len += 1;
        const name_len = try word(reader);
        if (name_len == 0) continue;
        if (name_len > HostName.max_len + 1) return error.NameServerFailure;
        var name: [HostName.max_len + 1]u8 = undefined;
        reader.readSliceAll(name[0..name_len]) catch return error.NameServerFailure;
        if (name[name_len - 1] != 0) return error.NameServerFailure;
        if (options.canonical_name_buffer) |buffer| {
            if (answers.len != 1) return error.NameServerFailure;
            const bytes = buffer[0 .. name_len - 1];
            @memcpy(bytes, name[0..bytes.len]);
            answers.items[answers.len] = .{ .canonical_name = HostName.init(bytes) catch return error.NameServerFailure };
            answers.len += 1;
        }
    }
    if (answers.len == 0) return error.NoAddressReturned;
    return answers;
}

fn word(reader: *std.Io.Reader) ReplyError!u32 {
    var bytes: [4]u8 = undefined;
    reader.readSliceAll(&bytes) catch return error.NameServerFailure;
    return std.mem.readInt(u32, &bytes, .big);
}

fn readAddress(reader: *std.Io.Reader, port: u16) ReplyError!IpAddress {
    // dnsproxyd writes big-endian addrinfo fields but a native Android sockaddr.
    _ = try word(reader); // flags
    const family = try word(reader);
    _ = try word(reader); // socket type
    _ = try word(reader); // protocol
    const len = try word(reader);
    const expected: usize = switch (family) {
        inet => 16,
        inet6 => 28,
        else => return error.NameServerFailure,
    };
    if (len != expected) return error.NameServerFailure;
    var bytes: [28]u8 = undefined;
    reader.readSliceAll(bytes[0..len]) catch return error.NameServerFailure;
    if (std.mem.readInt(u16, bytes[0..2], .little) != family) return error.NameServerFailure;
    if (family == inet) return .{ .ip4 = .{ .bytes = bytes[4..8].*, .port = port } };
    return .{ .ip6 = .{
        .bytes = bytes[8..24].*,
        .port = port,
        .interface = .{ .index = std.mem.readInt(u32, bytes[24..28], .little) },
    } };
}

const end = "\x00\x00\x00\x00";
const v4_record = "\x00\x00\x00\x01" ++ end ++ "\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x06\x00\x00\x00\x10" ++
    "\x02\x00\x00\x00\xc0\x00\x02\x01" ++ end ++ end ++ end;
const v6_record = "\x00\x00\x00\x01" ++ end ++ "\x00\x00\x00\x0a\x00\x00\x00\x01\x00\x00\x00\x06\x00\x00\x00\x1c" ++
    "\x0a\x00\x00\x00" ++ end ++ "\x20\x01\x0d\xb8" ++ end ++ end ++ "\x00\x00\x00\x01" ++ end ++ end;

test "Termux only selects Android DNS for names in the app environment" {
    try std.testing.expect(useAndroid(prefix, "api.example.org"));
    try std.testing.expect(!useAndroid(null, "api.example.org"));
    try std.testing.expect(!useAndroid("/usr/local", "api.example.org"));
    try std.testing.expect(!useAndroid(prefix ++ "/../other", "api.example.org"));
    try std.testing.expect(!useAndroid(prefix, "127.0.0.1"));
    try std.testing.expect(!useAndroid(prefix, "::1"));
    try std.testing.expect(!useAndroid(prefix, "100::"));
}

test "Termux DNS keeps both address families, the requested port and the IPv6 scope" {
    var reader: std.Io.Reader = .fixed(success ++ v6_record ++ v4_record ++ end);
    const answers = try readReply(&reader, .{ .port = 443 });
    try std.testing.expectEqual(2, answers.len);
    try std.testing.expect(answers.items[0].address.eql(&(try IpAddress.parse("2001:db8::1", 443))));
    try std.testing.expect(answers.items[1].address.eql(&(try IpAddress.parse("192.0.2.1", 443))));
    var scoped = (success ++ v6_record ++ end).*;
    scoped[52] = 7;
    reader = .fixed(&scoped);
    const result = try readReply(&reader, .{ .port = 80, .family = .ip6 });
    try std.testing.expectEqual(7, result.items[0].address.ip6.interface.index);
}

test "Termux DNS refuses a partial or mismatched answer and never publishes a valid prefix" {
    const good = success ++ v4_record ++ v6_record ++ end;
    for (0..good.len) |n| {
        var reader: std.Io.Reader = .fixed(good[0..n]);
        try std.testing.expectError(error.NameServerFailure, readReply(&reader, .{ .port = 443 }));
    }
    var reader: std.Io.Reader = .fixed(good);
    try std.testing.expectError(error.NameServerFailure, readReply(&reader, .{ .port = 443, .family = .ip4 }));
    reader = .fixed(success ++ end);
    try std.testing.expectError(error.NoAddressReturned, readReply(&reader, .{ .port = 443 }));
    reader = .fixed("401\x00");
    try std.testing.expectError(error.NameServerFailure, readReply(&reader, .{ .port = 443 }));
}

test "Termux DNS returns the canonical name in caller storage" {
    const named = v4_record[0 .. v4_record.len - 4] ++ "\x00\x00\x00\x0bmodel.test\x00";
    var name: [HostName.max_len]u8 = undefined;
    const options: HostName.LookupOptions = .{ .port = 443, .canonical_name_buffer = &name };
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeRequest(&writer, try HostName.init("model.test"), options);
    try std.testing.expectEqualStrings("getaddrinfo model.test ^ 2 0 1 6 0\x00", writer.buffered());
    var reader: std.Io.Reader = .fixed(success ++ named ++ end);
    const answers = try readReply(&reader, options);
    try std.testing.expectEqual(2, answers.len);
    try std.testing.expectEqualStrings("model.test", answers.items[1].canonical_name.bytes);
    try std.testing.expect(answers.items[1].canonical_name.bytes.ptr == name[0..].ptr);
}

test "Termux DNS refuses an oversized answer instead of dropping addresses" {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.writeAll(success);
    const limit = (Answers{}).items.len;
    for (0..limit) |_| try writer.writeAll(v4_record);
    try writer.writeAll(end);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    try std.testing.expectEqual(limit, (try readReply(&reader, .{ .port = 443 })).len);
    writer.end -= end.len;
    try writer.writeAll(v4_record ++ end);
    reader = .fixed(writer.buffered());
    try std.testing.expectError(error.NameServerFailure, readReply(&reader, .{ .port = 443 }));
}

test "Termux DNS requests TCP addresses on the default network" {
    const host = try HostName.init("model.test");
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeRequest(&writer, host, .{ .port = 443 });
    try std.testing.expectEqualStrings("getaddrinfo model.test ^ 0 0 1 6 0\x00", writer.buffered());
    writer = .fixed(&buf);
    try writeRequest(&writer, host, .{ .port = 443, .family = .ip4 });
    try std.testing.expectEqualStrings("getaddrinfo model.test ^ 0 2 1 6 0\x00", writer.buffered());
    writer = .fixed(&buf);
    try writeRequest(&writer, host, .{ .port = 443, .family = .ip6 });
    try std.testing.expectEqualStrings("getaddrinfo model.test ^ 0 10 1 6 0\x00", writer.buffered());
}

test "Termux DNS closes the result queue on timeout and cancellation" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.testing.allocator.print(".zig-cache/tmp/{s}/dns", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    const address = try std.Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const host = try HostName.init("model.test");
    var storage: [2]HostName.LookupResult = undefined;
    var queue: Queue = .init(&storage);
    var request = try io.concurrent(resolve, .{ io, host, &queue, HostName.LookupOptions{ .port = 443 }, path, lookup_timeout });
    {
        // A failed assertion must join the task before releasing its queue.
        errdefer _ = request.cancel(io) catch {};
        var fds = [_]std.posix.pollfd{.{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(1, try std.posix.poll(&fds, 3000));
    }
    try std.testing.expectError(error.Canceled, request.cancel(io));
    const peer = try server.accept(io);
    peer.close(io);
    try std.testing.expectError(error.Closed, queue.getOne(io));

    queue = .init(&storage);
    const short: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } };
    try std.testing.expectError(error.NameServerFailure, resolve(io, host, &queue, .{ .port = 443 }, path, short));
    try std.testing.expectError(error.Closed, queue.getOne(io));
}

const fuzz_bytes = 4096;
fn fuzzResolver(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_bytes]u8 = undefined;
    const n: usize = @intCast(smith.slice(&buffer));
    var reader: std.Io.Reader = .fixed(buffer[0..n]);
    const answers = readReply(&reader, .{ .port = 8181 }) catch return;
    try std.testing.expect(answers.len > 0 and answers.len <= answers.items.len);
    for (answers.items[0..answers.len]) |item| try std.testing.expectEqual(8181, item.address.getPort());
    const used = n - reader.bufferedLen();
    try std.testing.expect(std.mem.endsWith(u8, buffer[0..used], end));
}

test "Termux DNS accepts only bounded complete address lists on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzResolver, .{
        .corpus = &(@import("fuzz_seed").slices(.{ success ++ v4_record ++ end, success ++ v6_record ++ v4_record ++ end, success ++ v4_record, "401\x00", "" }) ++ @import("fuzz_corpus").termux_dns.*),
    });
}

test "every saved input of the termux_dns fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").termux_dns, fuzz_bytes);
}
