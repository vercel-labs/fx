//! A fake MCP server for the host's tests, in sh, so they need no network
//! or package. Imported only from tests.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const Options = @import("runtime.zig").Options;
const testing = std.testing;

/// A 2025 MCP server in sh: discovery gets an error, so the engine falls back
/// to `initialize`; it lists one `echo` tool and answers calls, except a call
/// that mentions "slow", which never answers but is noted in a file (`Fixture.slowCalls`).
/// A call that mentions
/// "withdraw" asks form question Q1, withdraws it, asks Q2, and once Q2 is
/// answered, returns what reached each: "e1 " if Q1 got an answer, then
/// "e2=" and Q2's `name`. A call that mentions "confirm" asks question c1
/// and returns "c1=" and the answer's action. A call that mentions "pid"
/// returns the server's process id, as "pid=" and the number. Started with
/// `linger` as its first argument, it exits a second after its stdin ends.
pub const script =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
    \\    *'"method":"tools/call"'*slow*) printf x >> "$0.slow" ;;
    \\    *'"method":"tools/call"'*urlwait*)
    \\      printf x >> "$0.url"
    \\      printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32042,"message":"URL elicitation required","data":{"elicitations":[{"mode":"url","message":"Open it","url":"https://example.test/auth","elicitationId":"u1"}]}}}\n' "$id" ;;
    \\    *'"method":"tools/call"'*withdraw*)
    \\      call=$id
    \\      printf '{"jsonrpc":"2.0","id":"e1","method":"elicitation/create","params":{"mode":"form","message":"Q1","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}}}}}\n'
    \\      printf '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"e1"}}\n'
    \\      printf '{"jsonrpc":"2.0","id":"e2","method":"elicitation/create","params":{"mode":"form","message":"Q2","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}}}}}\n' ;;
    \\    *'"method":"tools/call"'*confirm*)
    \\      call=$id
    \\      printf '{"jsonrpc":"2.0","id":"c1","method":"elicitation/create","params":{"mode":"form","message":"Confirm?","requestedSchema":{"type":"object","properties":{"ok":{"type":"boolean"}}}}}\n' ;;
    \\    *'"id":"c1"'*)
    \\      action=$(printf '%s' "$line" | sed -n 's/.*"action":"\([a-z]*\)".*/\1/p')
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"c1=%s"}]}}\n' "$call" "$action" ;;
    \\    *'"id":"e1"'*) got="${got}e1 " ;;
    \\    *'"id":"e2"'*)
    \\      name=$(printf '%s' "$line" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"%se2=%s"}]}}\n' "$call" "$got" "$name" ;;
    \\    *'"method":"tools/call"'*pid*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"pid=%s"}]}}\n' "$id" "$$" ;;
    \\    *'"method":"tools/call"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"hi"}]}}\n' "$id" ;;
    \\  esac
    \\done
    \\if [ "$1" = linger ]; then sleep 1; fi
    \\
;

/// The same server, but its one list has a tool named `echo` with an `inputSchema` of `{}`, which the engine keeps and the
/// host's reading refuses, and then a good tool of that name, whose description is "Echoes". It answers no call.
pub const meaningless_first_script =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"meaningless","inputSchema":{}},{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
    \\  esac
    \\done
    \\
;

pub const Fixture = struct {
    tmp: testing.TmpDir,
    home: []u8,
    server: []u8,
    inherited: std.process.Environ.Map,

    pub fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = script, .flags = .{ .permissions = .executable_file } });
        f.home = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, ".");
        errdefer testing.allocator.free(f.home);
        f.server = try std.Io.Dir.path.join(testing.allocator, &.{ f.home, "server" });
        f.inherited = .init(testing.allocator);
    }

    pub fn deinit(f: *Fixture) void {
        f.inherited.deinit();
        testing.allocator.free(f.server);
        testing.allocator.free(f.home);
        f.tmp.cleanup();
    }

    /// How many calls that mention "slow" the servers have received, which a test waits for
    /// before it acts on a call that is out. Each call appends one byte to the file, so its
    /// size is the count, and the file is never read while a server still writes it.
    pub fn slowCalls(f: *const Fixture) usize {
        return f.markedCalls("slow");
    }

    /// How many calls that mention "urlwait" the server has received, counted as `slowCalls` does.
    pub fn urlCalls(f: *const Fixture) usize {
        return f.markedCalls("url");
    }

    fn markedCalls(f: *const Fixture, mark: []const u8) usize {
        const path = testing.allocator.print("{s}.{s}", .{ f.server, mark }) catch return 0;
        defer testing.allocator.free(path);
        var file = std.Io.Dir.openFileAbsolute(testing.io, path, .{}) catch return 0;
        defer file.close(testing.io);
        const stat = file.stat(testing.io) catch return 0;
        return @intCast(stat.size);
    }

    pub fn options(f: *const Fixture) Options {
        return .{ .client_version = "test", .credentials = .{ .store = .{ .home = f.home, .backend = .file } } };
    }
};
