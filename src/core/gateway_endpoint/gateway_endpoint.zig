//! The public or local AI Gateway: the profile's `gateway_endpoint` setting,
//! the key file it names, and the text fx shows when either cannot be used.
//!
//! This is the one place that answers whether the setting is on, and with
//! which address and key. While it is on, every AI Gateway request goes to
//! that address with that key: `credentials` asks here for the Gateway
//! credential, and the gateway URL readers ask here for the address. Only
//! the legacy `key_file` form lets environment variables move the address.
//!
//! fx reads the setting once per process, and the key file each time it
//! loads the Gateway credential. A person or a setup tool writes both; fx
//! never writes or deletes either. libfx and host-managed auth leave the
//! setting out: their host supplies the Gateway credential.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const gateway_base_url = @import("../shared/gateway_base_url.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const key_file_store = @import("key_file.zig");
const secret = @import("../auth/secret.zig");

const Allocator = std.mem.Allocator;

/// The key after trimming, and the key file on disk, inclusive: the bound
/// fx's own key file store uses.
pub const max_key_bytes = 8 * 1024;
pub const public_origin = "https://ai-gateway.vercel.sh";
pub const max_base_url_bytes = public_origin.len + 1;
const max_loopback_bytes = "http://127.0.0.1:65535/".len;
pub const max_key_file_name_bytes = 64;

/// The path every Gateway chat request takes under the base URL.
pub const chat_path = "/v4/ai/language-model";

/// The JSON Schema patterns of the setting's members, which `settings_keys`
/// publishes. `parse` accepts exactly the strings these accept; a test runs
/// one table through both.
pub const base_url_pattern = "^(https://ai-gateway\\.vercel\\.sh/?|" ++ loopback_pattern[1 .. loopback_pattern.len - 1] ++ ")$";
pub const loopback_pattern = "^http://(127\\.0\\.0\\.1|\\[::1\\]):(6553[0-5]|655[0-2][0-9]|65[0-4][0-9]{2}|6[0-4][0-9]{3}|[1-5][0-9]{4}|[1-9][0-9]{0,3})/?$";
pub const key_file_pattern = "^[A-Za-z0-9][A-Za-z0-9._-]{0,59}\\.key$";

pub const LoadError = error{
    GatewayEndpointInvalid,
    GatewayEndpointAuthInvalid,
    BearerFileMissing,
    BearerFileInsecure,
    BearerFileInvalid,
    BearerFileUnreadable,
    BearerFileTooLarge,
    GatewayEndpointAddressConflict,
    GatewayEndpointOriginInvalid,
    GatewayEndpointBaseUrlInvalid,
    GatewayEndpointKeyFileNameInvalid,
    GatewayEndpointKeyFileMissing,
    GatewayEndpointKeyFileNotRegular,
    GatewayEndpointKeyFileNotOwned,
    GatewayEndpointKeyFileInsecure,
    GatewayEndpointKeyFileLinked,
    GatewayEndpointKeyFileTooLarge,
    GatewayEndpointKeyFileEmpty,
    GatewayEndpointKeyFileMalformed,
    GatewayEndpointKeyFileUnreadable,
    GatewayEndpointUnsupported,
};

/// A short fixed-size string: a saved address or a key file name.
fn Text(comptime capacity: usize) type {
    return struct {
        len: u8 = 0,
        bytes: [capacity]u8 = @splat(0),

        fn init(text: []const u8) @This() {
            var value: @This() = .{ .len = @intCast(text.len) };
            @memcpy(value.bytes[0..text.len], text);
            return value;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// Only the legacy form allows an environment override to change the destination.
pub const Config = struct {
    origin: Text(max_base_url_bytes),
    source: enum { key_file, bearer_file } = .key_file,
    key_file: Text(max_key_file_name_bytes),
};

/// The setting while it is on, with the addresses fx sends to.
pub const Active = struct {
    config: Config,
    /// Where every Gateway request goes: `FX_GATEWAY_BASE_URL` when it is
    /// accepted, otherwise the saved address.
    base_url: []const u8,
    /// `base_url` with the chat path. `FX_GATEWAY_CHAT_URL` still wins for
    /// chat, where the chat URL is resolved.
    chat_url: []const u8,
    /// What fx says when no connection to `base_url` could be made.
    unreachable_text: []const u8,
};

pub const Setting = union(enum) {
    /// No `gateway_endpoint` in the profile: fx behaves as it does without
    /// the setting.
    off,
    on: Active,
    /// The setting is there but cannot be used. No other credential stands
    /// in for it.
    unusable: LoadError,
};

// ---------------------------------------------------------------------------
// The setting. Pure: no I/O, no clock, no allocation.

pub fn parse(value: std.json.Value) LoadError!Config {
    if (value != .object) return error.GatewayEndpointInvalid;
    const base_url = stringMember(value.object, "base_url") orelse return error.GatewayEndpointInvalid;
    if (value.object.get("auth")) |auth| {
        if (value.object.count() != 2) return error.GatewayEndpointAuthInvalid;
        const name = parseBearerFile(auth) orelse return error.GatewayEndpointAuthInvalid;
        const origin = if (std.mem.eql(u8, base_url, public_origin) or std.mem.eql(u8, base_url, public_origin ++ "/"))
            public_origin
        else
            parseOrigin(base_url) orelse return error.GatewayEndpointOriginInvalid;
        return .{ .origin = .init(origin), .key_file = .init(name), .source = .bearer_file };
    }
    const key_file = stringMember(value.object, "key_file") orelse return error.GatewayEndpointInvalid;
    const origin = parseOrigin(base_url) orelse return error.GatewayEndpointBaseUrlInvalid;
    if (!isKeyFileName(key_file)) return error.GatewayEndpointKeyFileNameInvalid;
    return .{ .origin = .init(origin), .key_file = .init(key_file) };
}

/// Returns a filename borrowed from the profile, never a token.
pub fn parseBearerFile(auth: std.json.Value) ?[]const u8 {
    if (auth != .object or auth.object.count() != 2) return null;
    const kind = stringMember(auth.object, "type") orelse return null;
    if (!std.mem.eql(u8, kind, "bearer")) return null;
    const name = stringMember(auth.object, "file") orelse return null;
    return if (isKeyFileName(name)) name else null;
}

fn stringMember(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const member = object.get(name) orelse return null;
    return if (member == .string) member.string else null;
}

/// `http://127.0.0.1:<port>` or `http://[::1]:<port>`, a port from 1 to 65535
/// with no leading zero, and at most one trailing `/`, which is dropped. Not
/// `localhost`, so a resolver never decides where the key goes.
fn parseOrigin(text: []const u8) ?[]const u8 {
    if (text.len > max_loopback_bytes) return null;
    const prefix = for ([_][]const u8{ "http://127.0.0.1:", "http://[::1]:" }) |candidate| {
        if (std.mem.startsWith(u8, text, candidate)) break candidate;
    } else return null;
    const origin = if (std.mem.endsWith(u8, text, "/")) text[0 .. text.len - 1] else text;
    const port = origin[prefix.len..];
    if (port.len == 0 or port.len > 5 or port[0] == '0') return null;
    var value: u32 = 0;
    for (port) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    if (value > std.math.maxInt(u16)) return null;
    return origin;
}

/// One name inside fx's folder: no `/`, no `..`, no absolute path, so the
/// settings can never make fx read another file and send it to a port.
pub fn isKeyFileName(name: []const u8) bool {
    if (name.len < ".key".len + 1 or name.len > max_key_file_name_bytes) return false;
    if (!std.mem.endsWith(u8, name, ".key")) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name[0 .. name.len - ".key".len]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

/// Leading and trailing space, tab, CR and LF go; what remains is 1 to 8192
/// bytes, each `0x21` to `0x7E`. Returns a slice of `bytes`. fx does not
/// interpret the key.
pub fn validateKey(bytes: []const u8) LoadError![]const u8 {
    const key = std.mem.trim(u8, bytes, " \t\r\n");
    if (key.len == 0) return error.GatewayEndpointKeyFileEmpty;
    if (key.len > max_key_bytes) return error.GatewayEndpointKeyFileMalformed;
    for (key) |c| if (c < 0x21 or c > 0x7e) return error.GatewayEndpointKeyFileMalformed;
    return key;
}

/// The setting found in the profile `settings.json` bytes, with the
/// environment's base URL override, or `.off` when the profile object omits
/// it. Malformed JSON or a non-object root returns `.off` so `fx` stays usable
/// with defaults (the config loader emits a failure diagnostic). The addresses
/// are allocated from `alloc`.
fn fromSettings(alloc: Allocator, bytes: []const u8, base_url_override: ?[]const u8) Allocator.Error!Setting {
    return fromProfile(alloc, bytes, base_url_override, null);
}

fn conflicts(override: ?[]const u8, expected: []const u8) bool {
    const url = override orelse return false;
    return std.mem.trim(u8, url, " \t\r\n").len != 0 and !std.mem.eql(u8, url, expected);
}

fn fromProfile(alloc: Allocator, bytes: []const u8, base_url_override: ?[]const u8, chat_override: ?[]const u8) Allocator.Error!Setting {
    // Unparseable or non-object settings.json leaves gateway_endpoint `.off` so
    // `fx` stays usable with defaults (User #5); the config loader already emits
    // a loud failure diagnostic for the broken file.
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .off,
    };
    defer parsed.deinit();
    return fromProfileValue(alloc, parsed.value, base_url_override, chat_override);
}

fn fromProfileValue(alloc: Allocator, root: std.json.Value, base_url_override: ?[]const u8, chat_override: ?[]const u8) Allocator.Error!Setting {
    if (root != .object) return .off;
    const value = root.object.get("gateway_endpoint") orelse return .off;
    const config = parse(value) catch |err| return .{ .unusable = err };
    if (config.source == .bearer_file) {
        var chat: [max_base_url_bytes + chat_path.len]u8 = undefined;
        const expected = std.mem.print(&chat, "{s}{s}", .{ config.origin.slice(), chat_path }) catch return .{ .unusable = error.GatewayEndpointInvalid };
        if (conflicts(base_url_override, config.origin.slice()) or conflicts(chat_override, expected))
            return .{ .unusable = error.GatewayEndpointAddressConflict };
    }
    const base_url = switch (gateway_base_url.decide(base_url_override)) {
        .accepted => |url| std.mem.trimEnd(u8, url, "/"),
        .unset, .refused => config.origin.slice(),
    };
    const owned_base = try alloc.dupe(u8, base_url);
    errdefer alloc.free(owned_base);
    const chat_url = try std.mem.concat(alloc, u8, &.{ base_url, chat_path });
    errdefer alloc.free(chat_url);
    return .{ .on = .{
        .config = config,
        .base_url = owned_base,
        .chat_url = chat_url,
        .unreachable_text = try std.mem.concat(alloc, u8, &.{ text_unreachable_prefix, originOf(base_url), text_unreachable_suffix }),
    } };
}

fn processAllocator() Allocator {
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    return std.heap.page_allocator;
}

/// The scheme and address of `url`, with no path, query or fragment: what fx
/// names, since an `FX_GATEWAY_BASE_URL` can carry a secret after its address.
fn originOf(url: []const u8) []const u8 {
    const address_start = (std.mem.find(u8, url, "://") orelse return url) + "://".len;
    const address_end = std.mem.findAnyPos(u8, url, address_start, "/?#") orelse url.len;
    return url[0..address_end];
}

// ---------------------------------------------------------------------------
// The process's setting.

var cached: Setting = .off;
var cache_state = std.atomic.Value(u8).init(0);
const cache_empty = 0;
const cache_filling = 1;
const cache_ready = 2;

/// The setting tests see. Off unless a test sets it, so a developer's own
/// profile never reaches the unit tests.
pub var test_setting: Setting = .off;

/// The process's setting, read from the profile on first use and kept.
pub fn current() *const Setting {
    if (comptime build_options.libfx) return &.off;
    if (builtin.is_test) return &test_setting;
    while (true) switch (cache_state.load(.acquire)) {
        cache_ready => return &cached,
        cache_empty => if (cache_state.cmpxchgStrong(cache_empty, cache_filling, .acquire, .monotonic) == null) {
            cached = readSetting(processAllocator());
            cache_state.store(cache_ready, .release);
            return &cached;
        },
        else => std.atomic.spinLoopHint(),
    };
}

/// Seeds the one-time process cache from the already-parsed active profile
/// `settings.json` root (or `null` when the file is absent), avoiding a second
/// read and JSON parse of `settings.json` during startup.
pub fn seedFromProfileValue(root: ?std.json.Value) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) return;
    if (cache_state.load(.acquire) != cache_empty) return;
    if (cache_state.cmpxchgStrong(cache_empty, cache_filling, .acquire, .monotonic) != null) return;
    cached = blk: {
        if (io_mod.getenv("FX_AUTH_MODE")) |mode| if (std.mem.eql(u8, mode, "host-managed")) break :blk .off;
        const value = root orelse break :blk .off;
        break :blk fromProfileValue(
            processAllocator(),
            value,
            io_mod.getenv(gateway_base_url.env_name),
            io_mod.getenv("FX_GATEWAY_CHAT_URL"),
        ) catch .{ .unusable = error.GatewayEndpointInvalid };
    };
    cache_state.store(cache_ready, .release);
}

fn readSetting(alloc: Allocator) Setting {
    // A host that manages auth supplies the Gateway credential itself.
    if (io_mod.getenv("FX_AUTH_MODE")) |mode| if (std.mem.eql(u8, mode, "host-managed")) return .off;
    const config_runtime = @import("../config/config_runtime.zig");
    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    const bytes = config_runtime.readProfileSettings(scratch.allocator()) catch return .off;
    const text = bytes orelse return .off;
    var parsed = std.json.parseFromSlice(std.json.Value, scratch.allocator(), text, .{}) catch return .off;
    defer parsed.deinit();
    // The addresses live as long as the process.
    return fromProfileValue(alloc, parsed.value, io_mod.getenv(gateway_base_url.env_name), io_mod.getenv("FX_GATEWAY_CHAT_URL")) catch .{ .unusable = error.GatewayEndpointInvalid };
}

/// Whether the setting is in the profile, usable or not.
pub fn isSet() bool {
    return current().* != .off;
}

/// The setting while it is on and usable, or null.
pub fn active() ?*const Active {
    return switch (current().*) {
        .on => |*value| value,
        .off, .unusable => null,
    };
}

/// The Gateway base URL while the setting is on, or null.
pub fn baseUrl() ?[]const u8 {
    const value = active() orelse return null;
    return value.base_url;
}

/// The address `fx status`, `/status` and `fx doctor` show while the setting
/// is on: `baseUrl` with no path, query or fragment. Null otherwise.
pub fn shownBaseUrl() ?[]const u8 {
    return originOf(baseUrl() orelse return null);
}

/// The Gateway chat URL while the setting is on, or null.
pub fn chatUrl() ?[]const u8 {
    const value = active() orelse return null;
    return value.chat_url;
}

/// Reads and checks the key the setting names in fx's folder: null while
/// the setting is off, the setting's error while it is unusable. The caller
/// owns the key and frees it with `secret.zeroAndFree`.
pub fn loadKey(alloc: Allocator) (Allocator.Error || LoadError)!?[]u8 {
    const value = switch (current().*) {
        .off => return null,
        .unusable => |err| return err,
        .on => |*value| value,
    };
    const name = value.config.key_file.slice();
    return if (value.config.source == .key_file) try readKeyFile(alloc, name) else try loadKeyFile(alloc, name);
}

pub fn requestFile() ?[]const u8 {
    const value = active() orelse return null;
    return if (value.config.source == .bearer_file) value.config.key_file.slice() else null;
}

pub fn changed(alloc: Allocator, name: []const u8, used: []const u8) (Allocator.Error || LoadError)!bool {
    const next = try replacement(alloc, name, used) orelse return false;
    secret.zeroAndFree(alloc, next);
    return true;
}

/// Caller wipes and frees a changed token. Never resend an unchanged one.
pub fn replacement(alloc: Allocator, name: []const u8, used: []const u8) (Allocator.Error || LoadError)!?[]u8 {
    const next = try loadKeyFile(alloc, name);
    if (!std.mem.eql(u8, used, next)) return next;
    secret.zeroAndFree(alloc, next);
    return null;
}

/// Caller wipes and frees the returned token.
pub fn loadKeyFile(alloc: Allocator, name: []const u8) (Allocator.Error || LoadError)![]u8 {
    return readKeyFile(alloc, name) catch |err| switch (err) {
        error.GatewayEndpointKeyFileMissing => error.BearerFileMissing,
        error.GatewayEndpointKeyFileNotOwned, error.GatewayEndpointKeyFileInsecure, error.GatewayEndpointKeyFileLinked, error.GatewayEndpointKeyFileNotRegular => error.BearerFileInsecure,
        error.GatewayEndpointKeyFileEmpty, error.GatewayEndpointKeyFileMalformed => error.BearerFileInvalid,
        error.GatewayEndpointKeyFileTooLarge => error.BearerFileTooLarge,
        error.GatewayEndpointKeyFileUnreadable => error.BearerFileUnreadable,
        else => err,
    };
}

fn readKeyFile(alloc: Allocator, name: []const u8) (Allocator.Error || LoadError)![]u8 {
    if (comptime build_options.libfx) return error.GatewayEndpointUnsupported;
    if (io_mod.getenv("FX_AUTH_MODE")) |mode| if (std.mem.eql(u8, mode, "host-managed")) return error.GatewayEndpointUnsupported;
    if (!isKeyFileName(name)) return error.GatewayEndpointKeyFileNameInvalid;
    if (comptime !key_file_store.supported) return error.GatewayEndpointUnsupported;
    var folder = key_file_store.Folder.open(alloc) catch return error.GatewayEndpointKeyFileUnreadable;
    defer folder.close();
    return key_file_store.load(alloc, folder, name, .{});
}

/// `err` as one of this module's load errors, or null.
pub fn asLoadError(err: anyerror) ?LoadError {
    // libfx leaves the setting out, so none of its errors happen there.
    if (comptime build_options.libfx) return null;
    inline for (comptime @typeInfo(LoadError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(LoadError, name);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Text.

/// The text for one load failure, or null for an error this module does not
/// name. `~/.fx` reads as `$FX_HOME` when it is set.
pub noinline fn failureText(err: anyerror) ?[]const u8 {
    if (comptime build_options.libfx) return null;
    return switch (err) {
        error.GatewayEndpointInvalid => profile_paths.displayText(text_invalid),
        error.BearerFileMissing => "The bearer token file is missing. Check auth.file in your profile.",
        error.BearerFileInsecure => "Use a regular bearer token file you own with no links or extra access permissions. Run chmod 600 on the file.",
        error.BearerFileInvalid => "The bearer token file must contain one nonempty token without spaces.",
        error.BearerFileTooLarge => "The bearer token file is larger than 8192 bytes.",
        error.BearerFileUnreadable => "Could not read the bearer token file. Check auth.file in your profile.",
        error.GatewayEndpointAuthInvalid => "Use gateway_endpoint.auth with type bearer and one .key file. Remove key_file and other token sources.",
        error.GatewayEndpointOriginInvalid => "Set gateway_endpoint.base_url to " ++ public_origin ++ " or a loopback HTTP address with a port.",
        error.GatewayEndpointAddressConflict => "Gateway address conflict: remove FX_GATEWAY_BASE_URL and FX_GATEWAY_CHAT_URL or match the profile address.",
        error.GatewayEndpointBaseUrlInvalid => text_base_url_invalid,
        error.GatewayEndpointKeyFileNameInvalid => text_key_file_name_invalid,
        error.GatewayEndpointKeyFileMissing => text_key_file_missing,
        error.GatewayEndpointKeyFileNotRegular => text_key_file_not_regular,
        error.GatewayEndpointKeyFileNotOwned => text_key_file_not_owned,
        error.GatewayEndpointKeyFileInsecure => text_key_file_insecure,
        error.GatewayEndpointKeyFileLinked => text_key_file_linked,
        error.GatewayEndpointKeyFileTooLarge => text_key_file_too_large,
        error.GatewayEndpointKeyFileEmpty => text_key_file_empty,
        error.GatewayEndpointKeyFileMalformed => text_key_file_malformed,
        error.GatewayEndpointKeyFileUnreadable => text_key_file_unreadable,
        error.GatewayEndpointUnsupported => text_unsupported,
        else => null,
    };
}

/// The words for a connection to `url` that could not be made, while the
/// setting is on and `url` is the endpoint's: whatever runs the gateway is not
/// running, so the person's network is not the cause. Null otherwise, such as
/// for an `FX_GATEWAY_CHAT_URL` on another port. Lives as long as the process.
pub fn unreachableText(url: []const u8) ?[]const u8 {
    const value = active() orelse return null;
    if (!std.mem.startsWith(u8, url, value.base_url)) return null;
    const rest = url[value.base_url.len..];
    if (rest.len > 0 and rest[0] != '/') return null;
    return value.unreachable_text;
}

/// The line `fx login`, `/login` and `/provider` add while the setting is
/// there, or null.
pub fn inUseNote() ?[]const u8 {
    return if (isSet()) profile_paths.displayText(text_in_use) else null;
}

/// The line `fx logout` and `/logout` add while the setting is there, or null.
pub fn logoutNote() ?[]const u8 {
    return if (isSet()) profile_paths.displayText(text_logout) else null;
}

/// The name `fx status` and `fx doctor` give the Gateway credential while
/// the setting is there.
pub const source_label = "gateway endpoint";

const text_invalid = "gateway_endpoint in ~/.fx/settings.json needs base_url and either auth.file or key_file.";
const text_base_url_invalid = "gateway_endpoint.base_url must be http://127.0.0.1:<port> or http://[::1]:<port>.";
const text_key_file_name_invalid = "gateway_endpoint.key_file must be a .key filename with no folder.";
const text_key_file_missing = "The gateway endpoint key file is missing.";
const text_key_file_not_regular = "Gateway endpoint key file must be a regular file.";
const text_key_file_not_owned = "Gateway endpoint key file is owned by another user.";
const text_key_file_insecure = "Other users can read the gateway endpoint key file; run chmod 600.";
const text_key_file_linked = "Gateway endpoint key file must not be hard-linked.";
const text_key_file_too_large = "Gateway endpoint key file is larger than 8192 bytes.";
const text_key_file_empty = "Gateway endpoint key file is empty.";
const text_key_file_malformed = "Gateway endpoint key file has invalid characters.";
const text_key_file_unreadable = "Could not read the gateway endpoint key file.";
const text_unsupported = "Gateway endpoint is not supported in this build.";
const text_unreachable_prefix = "Gateway endpoint at ";
const text_unreachable_suffix = " is not answering";
const text_in_use = "A gateway endpoint in ~/.fx/settings.json is in use; this sign-in applies once it is removed.";
const text_logout = "The gateway endpoint in ~/.fx/settings.json is still in use; signing out leaves it and its key file.";

// ---------------------------------------------------------------------------
// Tests.

test {
    _ = key_file_store;
}

/// Sets the setting tests see to `on` with `origin` and `key_file`, as the
/// profile would; call `resetForTest` after.
pub fn setForTest(origin: []const u8, key_file: []const u8) void {
    const kept = struct {
        var chat: [max_base_url_bytes + chat_path.len]u8 = undefined;
        var unreachable_text: [text_unreachable_prefix.len + max_base_url_bytes + text_unreachable_suffix.len]u8 = undefined;
    };
    test_setting = .{ .on = .{
        .config = .{ .origin = .init(origin), .key_file = .init(key_file) },
        .base_url = "",
        .chat_url = std.mem.print(&kept.chat, "{s}{s}", .{ origin, chat_path }) catch unreachable,
        .unreachable_text = std.mem.print(&kept.unreachable_text, "{s}{s}{s}", .{ text_unreachable_prefix, origin, text_unreachable_suffix }) catch unreachable,
    } };
    // The base is the kept origin's own bytes, as the profile's would be.
    test_setting.on.base_url = test_setting.on.config.origin.slice();
}

pub fn resetForTest() void {
    test_setting = .off;
}

fn freeSetting(alloc: Allocator, setting: Setting) void {
    if (setting == .on) {
        alloc.free(setting.on.base_url);
        alloc.free(setting.on.chat_url);
        alloc.free(setting.on.unreachable_text);
    }
}

test "the profile's setting is read with its addresses, and its absence is off" {
    const alloc = std.testing.allocator;
    try std.testing.expect(try fromSettings(alloc, "{}", null) == .off);
    try std.testing.expect(try fromSettings(alloc, "not json", null) == .off);
    try std.testing.expect(try fromSettings(alloc, "[]", null) == .off);
    try std.testing.expectEqual(error.GatewayEndpointInvalid, (try fromSettings(alloc, "{\"gateway_endpoint\":null}", null)).unusable);
    // A workspace entry cannot set it: only the top level is read.
    try std.testing.expect(try fromSettings(alloc,
        \\{"workspaces":{"/w":{"gateway_endpoint":{"base_url":"http://127.0.0.1:8787","key_file":"a.key"}}}}
    , null) == .off);

    const on = try fromSettings(alloc,
        \\{"gateway_endpoint":{"base_url":"http://127.0.0.1:8787/","key_file":"my-gateway.key","note":1}}
    , null);
    defer freeSetting(alloc, on);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", on.on.base_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/v4/ai/language-model", on.on.chat_url);
    try std.testing.expectEqualStrings("Gateway endpoint at http://127.0.0.1:8787 is not answering", on.on.unreachable_text);
    try std.testing.expectEqualStrings("my-gateway.key", on.on.config.key_file.slice());

    // FX_GATEWAY_BASE_URL moves every request, chat included; a refused one does not.
    const moved = try fromSettings(alloc,
        \\{"gateway_endpoint":{"base_url":"http://[::1]:8787","key_file":"a.key"}}
    , "http://127.0.0.1:9001/");
    defer freeSetting(alloc, moved);
    try std.testing.expectEqualStrings("http://127.0.0.1:9001", moved.on.base_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:9001/v4/ai/language-model", moved.on.chat_url);
    // An override carrying a path, query, or fragment is refused by `gateway_base_url.decide`,
    // leaving the configured endpoint unchanged.
    const secret_override = try fromSettings(alloc,
        \\{"gateway_endpoint":{"base_url":"http://[::1]:8787","key_file":"a.key"}}
    , "http://127.0.0.1:9001/p/tok_path?token=tok_query#tok_fragment");
    defer freeSetting(alloc, secret_override);
    try std.testing.expectEqualStrings("http://[::1]:8787", secret_override.on.base_url);
    try std.testing.expectEqualStrings("Gateway endpoint at http://[::1]:8787 is not answering", secret_override.on.unreachable_text);
    const refused = try fromSettings(alloc,
        \\{"gateway_endpoint":{"base_url":"http://[::1]:8787","key_file":"a.key"}}
    , "https://example.com");
    defer freeSetting(alloc, refused);
    try std.testing.expectEqualStrings("http://[::1]:8787", refused.on.base_url);

    const bad = try fromSettings(alloc,
        \\{"gateway_endpoint":{"base_url":"http://localhost:8787","key_file":"a.key"}}
    , null);
    try std.testing.expectEqual(error.GatewayEndpointBaseUrlInvalid, bad.unusable);
}

test "bearer token file requires a single source and a fixed Gateway address" {
    const alloc = std.testing.allocator;
    const profile =
        \\{"gateway_endpoint":{"base_url":"https://ai-gateway.vercel.sh/","auth":{"type":"bearer","file":"work.key"}}}
    ;
    const saved = try fromProfile(alloc, profile, null, null);
    defer freeSetting(alloc, saved);
    try std.testing.expect(saved == .on);
    try std.testing.expectEqualStrings(public_origin, saved.on.base_url);
    try std.testing.expectEqualStrings(public_origin ++ chat_path, saved.on.chat_url);
    try std.testing.expectEqual(error.GatewayEndpointAddressConflict, (try fromProfile(alloc, profile, null, "http://127.0.0.1:1234")).unusable);
    for ([_][]const u8{
        \\{"gateway_endpoint":{"base_url":"https://ai-gateway.vercel.sh","key_file":"a.key"}}
        ,
        \\{"gateway_endpoint":{"base_url":"http://127.0.0.1:80","key_file":"a.key","auth":{"type":"bearer","file":"b.key"}}}
        ,
        \\{"gateway_endpoint":{"base_url":"https://ai-gateway.vercel.sh.example.com","auth":{"type":"bearer","file":"a.key"}}}
        ,
        \\{"gateway_endpoint":{"base_url":"https://ai-gateway.vercel.sh//","auth":{"type":"bearer","file":"a.key"}}}
        ,
        \\{"gateway_endpoint":{"auth":{"type":"bearer","file":"a.key"}}}
        ,
    }) |invalid| {
        const setting = try fromSettings(alloc, invalid, null);
        defer freeSetting(alloc, setting);
        try std.testing.expect(setting == .unusable);
    }
}

test "parse names what is wrong with the setting" {
    const alloc = std.testing.allocator;
    const Case = struct { json: []const u8, err: LoadError };
    for ([_]Case{
        .{ .json = "[]", .err = error.GatewayEndpointInvalid },
        .{ .json = "{\"key_file\":\"a.key\"}", .err = error.GatewayEndpointInvalid },
        .{ .json = "{\"base_url\":\"http://127.0.0.1:1\"}", .err = error.GatewayEndpointInvalid },
        .{ .json = "{\"base_url\":8787,\"key_file\":\"a.key\"}", .err = error.GatewayEndpointInvalid },
        .{ .json = "{\"base_url\":\"http://localhost:8787\",\"key_file\":\"a.key\"}", .err = error.GatewayEndpointBaseUrlInvalid },
        .{ .json = "{\"base_url\":\"http://[::1]:8787/v1\",\"key_file\":\"a.key\"}", .err = error.GatewayEndpointBaseUrlInvalid },
        .{ .json = "{\"base_url\":\"http://127.0.0.1:8787?a=1\",\"key_file\":\"a.key\"}", .err = error.GatewayEndpointBaseUrlInvalid },
        .{ .json = "{\"base_url\":\"http://127.0.0.1:8787#a\",\"key_file\":\"a.key\"}", .err = error.GatewayEndpointBaseUrlInvalid },
        .{ .json = "{\"base_url\":\"http://127.0.0.1:8787\",\"key_file\":\"../a.key\"}", .err = error.GatewayEndpointKeyFileNameInvalid },
    }) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectError(case.err, parse(parsed.value));
    }
}

/// A small matcher for the two schema patterns above, so the test below can
/// hold the parser to what the schema publishes without a regex engine.
const PatternCheck = struct {
    fn baseUrl(text: []const u8) bool {
        const prefix: []const u8 = if (std.mem.startsWith(u8, text, "http://127.0.0.1:"))
            "http://127.0.0.1:"
        else if (std.mem.startsWith(u8, text, "http://[::1]:"))
            "http://[::1]:"
        else
            return false;
        var port = text[prefix.len..];
        if (std.mem.endsWith(u8, port, "/")) port = port[0 .. port.len - 1];
        if (port.len == 0 or port.len > 5) return false;
        for (port) |c| if (!std.ascii.isDigit(c)) return false;
        if (port[0] == '0') return false;
        const value = std.fmt.parseInt(u32, port, 10) catch return false;
        return value >= 1 and value <= 65535;
    }
};

test "the parser and the published patterns agree on one table" {
    const urls = [_][]const u8{
        "http://127.0.0.1:1",      "http://127.0.0.1:8787",    "http://127.0.0.1:8787/", "http://127.0.0.1:65535",
        "http://127.0.0.1:65535/", "http://127.0.0.1:0",       "http://127.0.0.1:65536", "http://127.0.0.1:08787",
        "http://127.0.0.1:",       "http://127.0.0.1",         "HTTP://127.0.0.1:8787",  "https://127.0.0.1:8787",
        "http://127.0.0.1:8787//", "http://127.0.0.1:8787/v1", "http://localhost:8787",  "http://[::1]:8787",
        "http://127.0.0.1:99999",  "http://127.0.0.2:8787",    " http://127.0.0.1:8787", "http://127.0.0.1:8787 ",
        "http://[::1]:1",          "http://[::1]:65535/",      "http://[::1]:0",         "http://[::1]:",
        "http://[::1]",            "http://[::1]:8787/v1",     "http://[::2]:8787",      "http://[0:0:0:0:0:0:0:1]:8787",
        "http://[::1]8787",        "http://::1:8787",          "http://[::1]:8787?a",    "http://127.0.0.1:8787#a",
        "http://127.0.0.1:+8787",  "http://127.0.0.1:8_787",
    };
    for (urls) |u| try std.testing.expectEqual(PatternCheck.baseUrl(u), parseOrigin(u) != null);
    const names = [_][]const u8{ "a.key", "A-b_c.d.key", ".key", "-a.key", "a.KEY", "a/b.key", "a key.key", "a.key.txt" };
    const expected = [_]bool{ true, true, false, false, false, false, false, false };
    for (names, expected) |name, want| try std.testing.expectEqual(want, isKeyFileName(name));
    var longest: [max_key_file_name_bytes]u8 = @splat('a');
    @memcpy(longest[max_key_file_name_bytes - 4 ..], ".key");
    try std.testing.expect(isKeyFileName(&longest));
    var too_long: [max_key_file_name_bytes + 1]u8 = @splat('a');
    @memcpy(too_long[max_key_file_name_bytes - 3 ..], ".key");
    try std.testing.expect(!isKeyFileName(&too_long));
}

test "validateKey trims the ends and refuses empty, inner space and control bytes" {
    try std.testing.expectEqualStrings("vck_abc", try validateKey(" \tvck_abc\r\n"));
    try std.testing.expectError(error.GatewayEndpointKeyFileEmpty, validateKey(" \r\n\t"));
    try std.testing.expectError(error.GatewayEndpointKeyFileMalformed, validateKey("vck abc"));
    try std.testing.expectError(error.GatewayEndpointKeyFileMalformed, validateKey("vck\nabc"));
    try std.testing.expectError(error.GatewayEndpointKeyFileMalformed, validateKey("vck\x7fabc"));
    var at_limit: [max_key_bytes]u8 = @splat('k');
    try std.testing.expectEqual(@as(usize, max_key_bytes), (try validateKey(&at_limit)).len);
    var over: [max_key_bytes + 1]u8 = @splat('k');
    try std.testing.expectError(error.GatewayEndpointKeyFileMalformed, validateKey(&over));
}

test "every load failure has its text" {
    inline for (comptime @typeInfo(LoadError).error_set.error_names.?) |name| {
        try std.testing.expect(failureText(@field(LoadError, name)) != null);
        try std.testing.expect(asLoadError(@field(anyerror, name)) != null);
    }
    try std.testing.expect(failureText(error.OutOfMemory) == null);
    try std.testing.expect(asLoadError(error.OutOfMemory) == null);
}

test "the notes and addresses follow the setting" {
    defer resetForTest();
    try std.testing.expect(!isSet());
    try std.testing.expect(baseUrl() == null and chatUrl() == null and inUseNote() == null and logoutNote() == null);
    try std.testing.expect(try loadKey(std.testing.allocator) == null);

    test_setting = .{ .unusable = error.GatewayEndpointBaseUrlInvalid };
    try std.testing.expect(isSet() and baseUrl() == null and inUseNote() != null);
    try std.testing.expectError(error.GatewayEndpointBaseUrlInvalid, loadKey(std.testing.allocator));

    setForTest("http://127.0.0.1:8787", "a.key");
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", baseUrl().?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/v4/ai/language-model", chatUrl().?);
    try std.testing.expect(logoutNote() != null);
}

test "a connection that fails is named as the endpoint's only for the endpoint's own address" {
    defer resetForTest();
    try std.testing.expect(unreachableText("http://127.0.0.1:8787/v4/ai/language-model") == null);
    test_setting = .{ .unusable = error.GatewayEndpointBaseUrlInvalid };
    try std.testing.expect(unreachableText("http://127.0.0.1:8787/v4/ai/language-model") == null);

    setForTest("http://127.0.0.1:8787", "a.key");
    const text = "Gateway endpoint at http://127.0.0.1:8787 is not answering";
    for ([_][]const u8{ "http://127.0.0.1:8787", "http://127.0.0.1:8787/v4/ai/language-model", "http://127.0.0.1:8787/coding-agent/v1/models" }) |url| {
        try std.testing.expectEqualStrings(text, unreachableText(url).?);
    }
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", shownBaseUrl().?);
    // An override's path, query and fragment are never shown.
    test_setting.on.base_url = "http://127.0.0.1:9001/p?token=tok_query#tok_fragment";
    try std.testing.expectEqualStrings("http://127.0.0.1:9001", shownBaseUrl().?);
    setForTest("http://127.0.0.1:8787", "a.key");
    // Another port, such as an FX_GATEWAY_CHAT_URL of its own, or the public gateway.
    for ([_][]const u8{ "http://127.0.0.1:87870/v4/ai/language-model", "http://127.0.0.1:9002/chat", "https://ai-gateway.vercel.sh/v4/ai/language-model" }) |url| {
        try std.testing.expect(unreachableText(url) == null);
    }
}

test "gateway endpoint settings, keys and addresses decode or are refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDecoders, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"gateway_endpoint\":{\"base_url\":\"http://127.0.0.1:8787\",\"key_file\":\"a.key\"}}",
            "{\"gateway_endpoint\":{\"base_url\":\"http://127.0.0.1:65535/\",\"key_file\":\"my-gateway.key\"}}",
            "{\"gateway_endpoint\":{\"base_url\":\"https://ai-gateway.vercel.sh\",\"auth\":{\"type\":\"bearer\",\"file\":\"a.key\"}}}",
            " vck_key\r\n",
            "http://127.0.0.1:9001/",
        }) ++ @import("fuzz_corpus").gateway_endpoint_settings.*),
    });
}

fn fuzzDecoders(_: void, smith: *std.testing.Smith) anyerror!void {
    var input: [max_key_bytes + 1]u8 = undefined;
    const bytes = input[0..@intCast(smith.slice(&input))];
    _ = validateKey(bytes) catch {};
    _ = isKeyFileName(bytes);
    _ = parseOrigin(bytes);
    var buf: [64 * 1024]u8 = undefined;
    for ([_]?[]const u8{ null, bytes }) |override| {
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const setting = fromSettings(fba.allocator(), bytes, override) catch continue;
        if (setting == .on) {
            try std.testing.expect(std.mem.startsWith(u8, setting.on.chat_url, setting.on.base_url));
            try std.testing.expect(std.mem.endsWith(u8, setting.on.unreachable_text, text_unreachable_suffix));
            try std.testing.expect(isKeyFileName(setting.on.config.key_file.slice()));
        }
    }
}

test "readSetting returns off when absent, omitted, malformed, or unreadable, and unusable on invalid gateway_endpoint" {
    if (comptime build_options.libfx) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_root);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // Absent settings.json -> .off.
    try std.testing.expect(readSetting(alloc) == .off);

    const write = struct {
        fn run(dir: std.Io.Dir, data: []const u8) !void {
            var file = try dir.createFile(io_mod.getIo(), "home/.fx/settings.json", .{ .truncate = true });
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), data);
        }
    }.run;

    // Valid object without gateway_endpoint -> .off.
    try write(tmp.dir, "{\"effort\":\"high\"}\n");
    try std.testing.expect(readSetting(alloc) == .off);

    // Unparseable or non-object settings.json -> .off (config diagnostic warns loudly).
    for ([_][]const u8{ "{broken", "[]" }) |data| {
        try write(tmp.dir, data);
        const setting = readSetting(alloc);
        defer freeSetting(alloc, setting);
        try std.testing.expect(setting == .off);
    }

    // Explicitly present malformed gateway_endpoint -> .unusable.
    try write(tmp.dir, "{\"gateway_endpoint\":\"bad\"}");
    {
        const setting = readSetting(alloc);
        defer freeSetting(alloc, setting);
        try std.testing.expectEqual(error.GatewayEndpointInvalid, setting.unusable);
    }

    // Read error / unsafe durable path (directory where settings.json belongs) -> .off.
    try tmp.dir.deleteFile(io_mod.getIo(), "home/.fx/settings.json");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/settings.json");
    const unreadable = readSetting(alloc);
    defer freeSetting(alloc, unreadable);
    try std.testing.expect(unreadable == .off);
}
