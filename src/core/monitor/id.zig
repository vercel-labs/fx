//! Pure label-to-ID slugging and clash resolution for monitors.
//!
//! IDs derive from the monitor's label (`"fx main CI"` -> `"fx-main-ci"`), fall
//! back to a short word for the monitor kind (`monitor`, `schedule`, `reminder`)
//! when empty or non-ASCII-only, never resemble backing `shell-N` or legacy
//! `mon-N` IDs, and stay strictly `[a-z0-9-]` so they are safe for filenames
//! and terminals.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const monitor = @import("monitor.zig");

const Allocator = std.mem.Allocator;

pub const max_base_len: usize = 24;
pub const max_id_len: usize = 64;
/// Minimum prefix kept when trimming a long slug back to a `-` word boundary.
const min_word_cut_len: usize = 8;

pub fn fallbackForKind(kind: monitor.SourceKind) []const u8 {
    return switch (kind) {
        .stream => "monitor",
        .scheduled_command => "schedule",
        .reminder => "reminder",
    };
}

fn isDigits(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// Whether `id` matches `shell-<digits>` or `mon-<digits>`.
pub fn isReservedId(id: []const u8) bool {
    if (std.mem.startsWith(u8, id, "shell-")) return isDigits(id["shell-".len..]);
    if (std.mem.startsWith(u8, id, "mon-")) return isDigits(id["mon-".len..]);
    return false;
}

/// Whether `slug` is reserved as a base ID: either it already matches `shell-N`
/// or `mon-N`, or it is bare `"shell"` / `"mon"` whose `-2` clash would match.
pub fn isReservedBase(slug: []const u8) bool {
    return std.mem.eql(u8, slug, "shell") or
        std.mem.eql(u8, slug, "mon") or
        isReservedId(slug);
}

/// Whether `id` is a valid newly minted monitor ID: 1..=64 bytes, strictly
/// `[a-z0-9-]`, no leading/trailing/double `-`, and not `shell-N` or `mon-N`.
pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    if (id[0] == '-' or id[id.len - 1] == '-') return false;
    var prev_dash = false;
    for (id) |byte| {
        if (byte == '-') {
            if (prev_dash) return false;
            prev_dash = true;
        } else if (std.ascii.isLower(byte) or std.ascii.isDigit(byte)) {
            prev_dash = false;
        } else {
            return false;
        }
    }
    return !isReservedId(id);
}

/// Computes the base slug (at most `max_base_len` bytes) into `buf`.
pub fn baseSlug(buf: *[max_base_len]u8, label: []const u8, kind: monitor.SourceKind) []const u8 {
    // Collect up to max_base_len + 2 bytes so we can tell if the slug exceeded
    // max_base_len and whether max_base_len itself landed right on a `-`.
    var raw: [max_base_len + 2]u8 = undefined;
    var len: usize = 0;
    var pending_dash = false;
    for (label) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            if (pending_dash and len > 0) {
                if (len < raw.len) {
                    raw[len] = '-';
                    len += 1;
                }
            }
            pending_dash = false;
            if (len < raw.len) {
                raw[len] = std.ascii.toLower(byte);
                len += 1;
            }
            if (len == raw.len) break;
        } else if (len > 0) {
            pending_dash = true;
        }
    }

    var cut = len;
    if (len > max_base_len) {
        if (raw[max_base_len] == '-') {
            cut = max_base_len;
        } else {
            var dash_pos: ?usize = null;
            var i: usize = max_base_len;
            while (i > min_word_cut_len) {
                i -= 1;
                if (raw[i] == '-') {
                    dash_pos = i;
                    break;
                }
            }
            cut = dash_pos orelse max_base_len;
        }
    }
    while (cut > 0 and raw[cut - 1] == '-') cut -= 1;

    const fallback = fallbackForKind(kind);
    if (cut == 0) {
        @memcpy(buf[0..fallback.len], fallback);
        return buf[0..fallback.len];
    }

    const candidate = raw[0..cut];
    if (isReservedBase(candidate)) {
        // Prefix with the kind word (`monitor-shell-3`, `schedule-mon-2`) so
        // the hint stays readable and can never match `shell-N` or `mon-N`,
        // even after a `-2` clash suffix.
        const total = @min(fallback.len + 1 + candidate.len, max_base_len);
        @memcpy(buf[0..fallback.len], fallback);
        buf[fallback.len] = '-';
        const rest_len = total - (fallback.len + 1);
        @memcpy(buf[fallback.len + 1 .. total], candidate[0..rest_len]);
        var out_len = total;
        while (out_len > 0 and buf[out_len - 1] == '-') out_len -= 1;
        return buf[0..out_len];
    }

    @memcpy(buf[0..candidate.len], candidate);
    return buf[0..candidate.len];
}

fn containsId(taken: []const []const u8, candidate: []const u8) bool {
    for (taken) |existing| {
        if (std.mem.eql(u8, existing, candidate)) return true;
    }
    return false;
}

/// Mints a unique ID for `(label, kind)` that does not appear in `taken`.
/// First tries `base`, then `"{base}-2"`, `"{base}-3"`, etc. Caller owns result.
pub fn mintUnique(
    alloc: Allocator,
    label: []const u8,
    kind: monitor.SourceKind,
    taken: []const []const u8,
) Allocator.Error![]u8 {
    var base_buf: [max_base_len]u8 = undefined;
    const base = baseSlug(&base_buf, label, kind);
    if (!containsId(taken, base)) return alloc.dupe(u8, base);

    var n: u64 = 2;
    while (true) : (n += 1) {
        var cand_buf: [max_id_len]u8 = undefined;
        const cand = std.mem.print(&cand_buf, "{s}-{d}", .{ base, n }) catch {
            return fmt_rt.allocPrint(alloc, "{s}-{d}", .{ fallbackForKind(kind), n });
        };
        if (!containsId(taken, cand)) return alloc.dupe(u8, cand);
    }
}

const max_id_fuzz_bytes: usize = 512;

fn fuzzMonitorId(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [max_id_fuzz_bytes]u8 = undefined;
    const raw = buffer[0..@intCast(smith.slice(&buffer))];
    const label = if (raw.len > 1) raw[1..] else "";
    const kind: monitor.SourceKind = switch (if (raw.len > 0) raw[0] % 3 else 0) {
        0 => .stream,
        1 => .scheduled_command,
        else => .reminder,
    };
    var buf: [max_base_len]u8 = undefined;
    const slug = baseSlug(&buf, label, kind);
    try std.testing.expect(slug.len >= 1 and slug.len <= max_base_len);
    try std.testing.expect(isValidId(slug));
    try std.testing.expect(!isReservedBase(slug));

    const first = try mintUnique(std.testing.allocator, label, kind, &.{});
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings(slug, first);
    try std.testing.expect(isValidId(first));

    const second = try mintUnique(std.testing.allocator, label, kind, &.{first});
    defer std.testing.allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(isValidId(second));
}

test "monitor id slugging produces valid, non-reserved ids for arbitrary bytes" {
    try std.testing.fuzz({}, fuzzMonitorId, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00fx main CI",
            "\x00🚀🔥",
            "\x01日本語チェック",
            "\x00shell 3",
            "\x01mon 2",
            "\x02",
        }) ++ @import("fuzz_corpus").monitor_id.*),
    });
}

test "every saved input of the monitor_id fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").monitor_id, max_id_fuzz_bytes);
}

test "baseSlug handles standard, emoji, CJK, long, reserved, and empty labels" {
    var buf: [max_base_len]u8 = undefined;
    try std.testing.expectEqualStrings("fx-main-ci", baseSlug(&buf, "fx main CI", .stream));
    try std.testing.expectEqualStrings("pr-42-deploy-prod", baseSlug(&buf, "  PR #42 — deploy/prod! ", .scheduled_command));
    try std.testing.expectEqualStrings("monitor", baseSlug(&buf, "🚀🔥", .stream));
    try std.testing.expectEqualStrings("schedule", baseSlug(&buf, "日本語チェック", .scheduled_command));
    try std.testing.expectEqualStrings("reminder", baseSlug(&buf, "", .reminder));
    try std.testing.expectEqualStrings("monitor-shell-3", baseSlug(&buf, "shell 3", .stream));
    try std.testing.expectEqualStrings("schedule-mon-2", baseSlug(&buf, "mon 2", .scheduled_command));
    try std.testing.expectEqualStrings("monitor-shell", baseSlug(&buf, "shell", .stream));
    try std.testing.expectEqualStrings("monitor-mon", baseSlug(&buf, "mon", .stream));
    try std.testing.expectEqualStrings("deploy-production-us", baseSlug(&buf, "deploy production us east cluster", .stream));

    const long_label = "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz";
    const cut = baseSlug(&buf, long_label, .stream);
    try std.testing.expectEqual(@as(usize, max_base_len), cut.len);
    try std.testing.expect(isValidId(cut));
}

test "mintUnique appends -2, -3 on clashes and skips existing taken ids" {
    const alloc = std.testing.allocator;
    const id1 = try mintUnique(alloc, "fx main CI", .stream, &.{});
    defer alloc.free(id1);
    try std.testing.expectEqualStrings("fx-main-ci", id1);

    const id2 = try mintUnique(alloc, "fx main CI", .stream, &.{"fx-main-ci"});
    defer alloc.free(id2);
    try std.testing.expectEqualStrings("fx-main-ci-2", id2);

    const id3 = try mintUnique(alloc, "fx main CI", .stream, &.{ "fx-main-ci", "fx-main-ci-2" });
    defer alloc.free(id3);
    try std.testing.expectEqualStrings("fx-main-ci-3", id3);

    // Clash on bare reserved words never yields shell-2 or mon-2.
    const sh2 = try mintUnique(alloc, "shell", .stream, &.{"monitor-shell"});
    defer alloc.free(sh2);
    try std.testing.expectEqualStrings("monitor-shell-2", sh2);
    try std.testing.expect(!isReservedId(sh2));
}
