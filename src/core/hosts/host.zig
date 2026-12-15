const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const wasm = @import("wasm.zig");

pub const TerminalSupport = enum {
    unsupported,
    supported,

    pub fn isSupported(self: TerminalSupport) bool {
        return self == .supported;
    }
};

pub const Capabilities = struct {
    process_control: bool,
    url_open: bool,
    native_url_open: bool,
    terminal: TerminalSupport,
};

pub const UrlOpenError = std.mem.Allocator.Error;

pub const UrlOpener = struct {
    context: ?*anyopaque = null,
    open_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) UrlOpenError!bool,
    /// Whether `open` starts a child and waits for it, as the native opener
    /// does on macOS and Linux. Only such an open is the input loop's listed
    /// wait (`input_loop_guard.KnownWait`).
    starts_child: bool = false,

    /// Borrows `url` for this call. The caller retains ownership. Returns
    /// `false` when the host cannot launch the URL so callers can keep a
    /// manual fallback available.
    pub fn open(
        self: UrlOpener,
        alloc: std.mem.Allocator,
        url: []const u8,
    ) UrlOpenError!bool {
        return self.open_fn(self.context, alloc, url);
    }
};

pub const unavailable_url_opener: UrlOpener = .{
    .open_fn = unavailableUrlOpen,
};

fn unavailableUrlOpen(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
) UrlOpenError!bool {
    return false;
}

pub const TerminalTitle = struct {
    context: ?*anyopaque = null,
    set_fn: *const fn (?*anyopaque, []const u8) void,
    clear_fn: *const fn (?*anyopaque) void,

    /// Borrows `label` for this call. Callers resolve what the label says; the
    /// provider only renders it. Terminal write failures are intentionally
    /// non-fatal because the title is presentation metadata.
    pub fn set(self: TerminalTitle, label: []const u8) void {
        self.set_fn(self.context, label);
    }

    pub fn clear(self: TerminalTitle) void {
        self.clear_fn(self.context);
    }
};

pub const unavailable_terminal_title: TerminalTitle = .{
    .set_fn = ignoreTerminalTitleSet,
    .clear_fn = ignoreTerminalTitleClear,
};

fn ignoreTerminalTitleSet(_: ?*anyopaque, _: []const u8) void {}

fn ignoreTerminalTitleClear(_: ?*anyopaque) void {}

pub const SecretStoreLoadError = std.mem.Allocator.Error || error{
    StoredKeyInsecure,
    StoredKeyUnreadable,
};

pub const SecretStoreWriteError = std.mem.Allocator.Error || error{
    StoredKeyWriteFailed,
    StoredKeyUnsupportedForKeychain,
};

pub const SecretStorePresence = enum {
    present,
    missing,
    unavailable,
};

pub const SecretStore = struct {
    context: ?*anyopaque = null,
    backend_label: []const u8,
    backend_label_fn: ?*const fn (?*anyopaque) []const u8 = null,
    presence_fn: *const fn (?*anyopaque) SecretStorePresence = unavailableSecretStorePresence,
    load_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
    ) SecretStoreLoadError!?[]u8,
    store_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) SecretStoreWriteError!void,
    store_interactive_fn: *const fn (
        ?*anyopaque,
    ) SecretStoreWriteError!bool,

    /// Names the backend currently answering for this store.
    pub fn backendLabel(self: SecretStore) []const u8 {
        if (self.backend_label_fn) |label_fn| return label_fn(self.context);
        return self.backend_label;
    }

    /// Reports only whether a secret exists. No secret bytes are returned or
    /// transferred across this host boundary.
    pub fn presence(self: SecretStore) SecretStorePresence {
        return self.presence_fn(self.context);
    }

    /// Returns an owned secret, or null when none is stored. The caller must
    /// zero and free a returned secret with the allocator passed to this call.
    pub fn load(
        self: SecretStore,
        alloc: std.mem.Allocator,
    ) SecretStoreLoadError!?[]u8 {
        return self.load_fn(self.context, alloc);
    }

    /// Borrows `value` for this call. The caller retains ownership.
    pub fn store(
        self: SecretStore,
        alloc: std.mem.Allocator,
        value: []const u8,
    ) SecretStoreWriteError!void {
        return self.store_fn(self.context, alloc, value);
    }

    /// Lets the host collect and store a secret without exposing its bytes to
    /// Core. Returns false when the host has no interactive secret prompt.
    pub fn storeInteractive(
        self: SecretStore,
    ) SecretStoreWriteError!bool {
        return self.store_interactive_fn(self.context);
    }
};

pub const unavailable_secret_store: SecretStore = .{
    .backend_label = "configured credential store",
    .presence_fn = missingSecretStorePresence,
    .load_fn = unavailableSecretStoreLoad,
    .store_fn = unavailableSecretStoreWrite,
    .store_interactive_fn = unavailableSecretStoreInteractiveWrite,
};

fn unavailableSecretStorePresence(_: ?*anyopaque) SecretStorePresence {
    return .unavailable;
}

fn missingSecretStorePresence(_: ?*anyopaque) SecretStorePresence {
    return .missing;
}

fn unavailableSecretStoreLoad(
    _: ?*anyopaque,
    _: std.mem.Allocator,
) SecretStoreLoadError!?[]u8 {
    return null;
}

fn unavailableSecretStoreWrite(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
) SecretStoreWriteError!void {
    return error.StoredKeyWriteFailed;
}

fn unavailableSecretStoreInteractiveWrite(
    _: ?*anyopaque,
) SecretStoreWriteError!bool {
    return false;
}

/// A failed read is an error, never an empty clipboard: `readText` returns null
/// only when the host has no reader or the read gave no text.
pub const ClipboardError = error{
    CopyFailed,
    ReadFailed,
    ReadTimedOut,
    ReadTooLarge,
    OutOfMemory,
};

pub const unavailable_clipboard = Clipboard{
    .copy_fn = copyUnavailable,
};

fn copyUnavailable(_: ?*anyopaque, _: []const u8) ClipboardError!bool {
    return false;
}

fn copy_file_unavailable(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) ClipboardError!bool {
    return false;
}

fn read_text_unavailable(_: ?*anyopaque, _: std.mem.Allocator) ClipboardError!?[]u8 {
    return null;
}

pub const Clipboard = struct {
    context: ?*anyopaque = null,
    copy_fn: *const fn (
        ?*anyopaque,
        []const u8,
    ) ClipboardError!bool,
    copy_file_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) ClipboardError!bool = copy_file_unavailable,
    read_text_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
    ) ClipboardError!?[]u8 = read_text_unavailable,
    /// Whether `copy` and `readText` start a child and wait for it, as the
    /// native clipboard does on macOS and Linux. Only such a call is the
    /// input loop's listed wait (`input_loop_guard.KnownWait`).
    starts_child: bool = false,

    /// Borrows `text` for this call. The caller retains ownership. Returns
    /// `false` when the host has no clipboard implementation.
    pub fn copy(
        self: Clipboard,
        text: []const u8,
    ) ClipboardError!bool {
        return self.copy_fn(self.context, text);
    }

    /// Borrows `path` for this call. The caller retains ownership. Returns
    /// `false` when the host cannot publish file references to its clipboard.
    pub fn copy_file(
        self: Clipboard,
        alloc: std.mem.Allocator,
        path: []const u8,
    ) ClipboardError!bool {
        return self.copy_file_fn(self.context, alloc, path);
    }

    /// Returns the clipboard text, owned by the caller, who frees it with
    /// `secret.zeroAndFree`: it may be a key the person copied (`RULES.md`
    /// R4.8). Returns null when the host
    /// has no clipboard reader, or when the read worked and found no text (the
    /// native host maps xclip's "target STRING not available" to this). A failed
    /// read returns an error instead, so it is never taken for an empty clipboard.
    pub fn readText(
        self: Clipboard,
        alloc: std.mem.Allocator,
    ) ClipboardError!?[]u8 {
        return self.read_text_fn(self.context, alloc);
    }
};

pub fn current() Capabilities {
    return capabilitiesForTarget(builtin.target.cpu.arch, builtin.target.os.tag);
}

fn capabilitiesForTarget(
    arch: std.Target.Cpu.Arch,
    os_tag: std.Target.Os.Tag,
) Capabilities {
    if (wasm.isTarget(arch)) {
        return .{
            .process_control = wasm.process_control,
            .url_open = false,
            .native_url_open = false,
            .terminal = terminalSupportForOs(os_tag),
        };
    }
    return nativeForOs(os_tag);
}

pub fn terminalSupportForOs(os_tag: std.Target.Os.Tag) TerminalSupport {
    return if (os_tag == .macos or os_tag == .linux)
        .supported
    else
        .unsupported;
}

pub fn nativeForOs(os_tag: std.Target.Os.Tag) Capabilities {
    return .{
        .process_control = os_tag != .windows and os_tag != .wasi,
        .url_open = os_tag == .macos or os_tag == .linux,
        .native_url_open = os_tag == .macos,
        .terminal = terminalSupportForOs(os_tag),
    };
}

/// Returns an owned description of the current operating system. The caller
/// owns the returned slice and must free it with `alloc`.
pub fn operatingSystemText(alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    if (comptime wasm.isTarget(builtin.target.cpu.arch)) {
        return wasm.operatingSystemText(alloc, builtin.target.os.tag);
    }
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return alloc.dupe(u8, @tagName(builtin.target.os.tag));
    }

    const uts = std.posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const release = std.mem.sliceTo(&uts.release, 0);
    if (release.len == 0) return alloc.dupe(u8, sysname);
    return fmt_rt.allocPrint(alloc, "{s} {s}", .{ sysname, release });
}

test "terminal title forwards borrowed label bytes and clear" {
    const Capture = struct {
        label: [64]u8 = undefined,
        label_len: usize = 0,
        clear_count: usize = 0,

        fn set(raw: ?*anyopaque, label: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.label_len = @min(label.len, self.label.len);
            @memcpy(self.label[0..self.label_len], label[0..self.label_len]);
        }

        fn clear(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.clear_count += 1;
        }

        fn label_text(self: *const @This()) []const u8 {
            return self.label[0..self.label_len];
        }
    };

    var capture = Capture{};
    const terminal_title = TerminalTitle{
        .context = &capture,
        .set_fn = Capture.set,
        .clear_fn = Capture.clear,
    };

    terminal_title.set("session name");
    terminal_title.clear();

    try std.testing.expectEqualStrings("session name", capture.label_text());
    try std.testing.expectEqual(@as(usize, 1), capture.clear_count);
}

test "unavailable terminal title accepts set and clear" {
    unavailable_terminal_title.set("provider/model");
    unavailable_terminal_title.clear();
}

test "native host capabilities expose process and URL support" {
    const macos = nativeForOs(.macos);
    try std.testing.expect(macos.process_control);
    try std.testing.expect(macos.url_open);
    try std.testing.expect(macos.native_url_open);
    try std.testing.expectEqual(TerminalSupport.supported, macos.terminal);

    const linux = nativeForOs(.linux);
    try std.testing.expect(linux.process_control);
    try std.testing.expect(linux.url_open);
    try std.testing.expect(!linux.native_url_open);
    try std.testing.expectEqual(TerminalSupport.supported, linux.terminal);

    const windows = nativeForOs(.windows);
    try std.testing.expect(!windows.process_control);
    try std.testing.expect(!windows.url_open);
    try std.testing.expect(!windows.native_url_open);
    try std.testing.expectEqual(TerminalSupport.unsupported, windows.terminal);

    const wasi = nativeForOs(.wasi);
    try std.testing.expect(!wasi.process_control);
    try std.testing.expect(!wasi.url_open);
    try std.testing.expect(!wasi.native_url_open);
    try std.testing.expectEqual(TerminalSupport.unsupported, wasi.terminal);

    try std.testing.expectEqual(
        TerminalSupport.unsupported,
        terminalSupportForOs(.freebsd),
    );
}

test "host boundary routes WebAssembly targets to WASM capabilities" {
    const emscripten = capabilitiesForTarget(.wasm32, .emscripten);
    try std.testing.expect(!emscripten.process_control);
    try std.testing.expect(!emscripten.url_open);
    try std.testing.expect(!emscripten.native_url_open);
    try std.testing.expectEqual(TerminalSupport.unsupported, emscripten.terminal);

    const wasi = capabilitiesForTarget(.wasm64, .wasi);
    try std.testing.expect(!wasi.process_control);
    try std.testing.expect(!wasi.url_open);
    try std.testing.expect(!wasi.native_url_open);
    try std.testing.expectEqual(TerminalSupport.unsupported, wasi.terminal);
}

test "unavailable URL opener keeps the manual fallback available" {
    try std.testing.expect(!try unavailable_url_opener.open(
        std.testing.allocator,
        "https://example.test",
    ));
}

test "unavailable secret store reports absence and refuses writes" {
    try std.testing.expectEqualStrings("configured credential store", unavailable_secret_store.backendLabel());
    try std.testing.expect((try unavailable_secret_store.load(std.testing.allocator)) == null);
    try std.testing.expectError(
        error.StoredKeyWriteFailed,
        unavailable_secret_store.store(std.testing.allocator, "secret"),
    );
    try std.testing.expect(!try unavailable_secret_store.storeInteractive());
}

test "unavailable clipboard rejects text and file references" {
    try std.testing.expect(!try unavailable_clipboard.copy("text"));
    try std.testing.expect(!try unavailable_clipboard.copy_file(std.testing.allocator, "/tmp/report.md"));
}

test "current host describes its operating system" {
    const text = try operatingSystemText(std.testing.allocator);
    defer std.testing.allocator.free(text);

    try std.testing.expect(text.len > 0);
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        try std.testing.expectEqualStrings(@tagName(builtin.target.os.tag), text);
    }
}
