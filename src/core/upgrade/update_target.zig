const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const max_manifest_bytes: usize = 4096;
/// The most bytes fx reads from a stable `latest.txt`.
pub const max_latest_version_bytes: usize = 128;
pub const max_version_bytes: usize = 32;
pub const max_revision_bytes: usize = 64;
const display_revision_bytes: usize = 7;
const min_revision_bytes: usize = display_revision_bytes;
pub const max_version_label_bytes: usize = max_version_bytes + 1 + display_revision_bytes + " (dev)".len;

pub const Channel = enum {
    stable,
    dev,

    pub fn parse(raw: []const u8) ?Channel {
        if (std.ascii.eqlIgnoreCase(raw, "stable")) return .stable;
        if (std.ascii.eqlIgnoreCase(raw, "dev")) return .dev;
        return null;
    }

    pub fn label(self: Channel) []const u8 {
        return @tagName(self);
    }
};

pub const CurrentBuild = struct {
    channel: Channel,
    version: []const u8,
    revision: []const u8,
    /// The build's number on main (`build.zig` `readBuildNumber`), or 0 when
    /// unknown, such as a build from a shallow checkout.
    build: u32 = 0,

    pub fn writeVersionLabel(self: CurrentBuild, out: []u8) ![]const u8 {
        if (self.channel != .dev) return fmt_rt.bufPrint(out, "{s}", .{self.version});
        if (displayRevision(self.revision)) |rev| {
            return fmt_rt.bufPrint(out, "{s}-{s} (dev)", .{ self.version, rev });
        }
        return fmt_rt.bufPrint(out, "{s} (dev)", .{self.version});
    }
};

pub const Target = union(Channel) {
    stable: Stable,
    dev: Dev,

    pub const Stable = struct {
        version: []u8,
        artifact_ref: []u8,
    };

    pub const Dev = struct {
        version: []u8,
        revision: []u8,
        artifact_ref: []u8,
        /// The manifest's `build`, or 0 when it has none.
        build: u32 = 0,
    };

    pub fn initStable(alloc: Allocator, raw_version: []const u8) !Target {
        const trimmed = std.mem.trim(u8, raw_version, " \t\r\n");
        const normalized_version = normalizeVersion(trimmed);
        if (!isValidVersion(normalized_version)) return error.InvalidVersion;

        const owned_version = try alloc.dupe(u8, normalized_version);
        errdefer alloc.free(owned_version);
        const artifact_ref = try alloc.dupe(u8, trimmed);
        return .{ .stable = .{
            .version = owned_version,
            .artifact_ref = artifact_ref,
        } };
    }

    pub fn parseDevManifest(alloc: Allocator, bytes: []const u8) !Target {
        if (bytes.len > max_manifest_bytes) return error.ManifestTooLarge;

        var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch
            return error.InvalidManifest;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidManifest;

        const version_value = parsed.value.object.get("version") orelse
            return error.InvalidManifest;
        const revision_value = parsed.value.object.get("commit") orelse
            return error.InvalidManifest;
        if (version_value != .string or revision_value != .string) {
            return error.InvalidManifest;
        }

        const normalized_version = normalizeVersion(version_value.string);
        const manifest_revision = revision_value.string;
        if (!isValidVersion(normalized_version) or !isValidRevision(manifest_revision)) {
            return error.InvalidManifest;
        }

        const owned_version = try alloc.dupe(u8, normalized_version);
        errdefer alloc.free(owned_version);
        const owned_revision = try alloc.dupe(u8, manifest_revision);
        errdefer alloc.free(owned_revision);
        const artifact_ref = try fmt_rt.allocPrint(alloc, "dev/{s}", .{manifest_revision});
        return .{ .dev = .{
            .build = manifestBuildNumber(parsed.value.object.get("build")),
            .version = owned_version,
            .revision = owned_revision,
            .artifact_ref = artifact_ref,
        } };
    }

    pub fn deinit(self: *Target, alloc: Allocator) void {
        switch (self.*) {
            .stable => |stable| {
                alloc.free(stable.version);
                alloc.free(stable.artifact_ref);
            },
            .dev => |dev| {
                alloc.free(dev.version);
                alloc.free(dev.revision);
                alloc.free(dev.artifact_ref);
            },
        }
        self.* = undefined;
    }

    pub fn channel(self: Target) Channel {
        return std.meta.activeTag(self);
    }

    pub fn version(self: Target) []const u8 {
        return switch (self) {
            .stable => |stable| stable.version,
            .dev => |dev| dev.version,
        };
    }

    pub fn revision(self: Target) ?[]const u8 {
        return switch (self) {
            .stable => null,
            .dev => |dev| dev.revision,
        };
    }

    pub fn artifactRef(self: Target) []const u8 {
        return switch (self) {
            .stable => |stable| stable.artifact_ref,
            .dev => |dev| dev.artifact_ref,
        };
    }

    /// The dev build's number, or 0 for a stable release or a manifest
    /// without one.
    pub fn build(self: Target) u32 {
        return switch (self) {
            .stable => 0,
            .dev => |dev| dev.build,
        };
    }

    /// A dev build installs only when it is newer: by build number when both
    /// builds carry one, so a stale manifest never downgrades fx, and
    /// otherwise when its commit differs.
    pub fn shouldInstall(self: Target, current: CurrentBuild) bool {
        if (self.channel() != current.channel) return true;
        return switch (self) {
            .stable => |stable| compareVersions(stable.version, current.version) == .gt,
            .dev => |dev| if (current.build > 0) dev.build > current.build else compareVersions(dev.version, current.version) != .lt and !revisionsEqual(dev.revision, current.revision),
        };
    }

    pub fn writeDisplayLabel(self: Target, out: []u8) ![]const u8 {
        return switch (self) {
            .stable => |stable| fmt_rt.bufPrint(out, "{s}", .{stable.version}),
            .dev => |dev| fmt_rt.bufPrint(out, "dev {s}", .{shortRevision(dev.revision)}),
        };
    }
};

pub fn normalizeVersion(raw: []const u8) []const u8 {
    if (raw.len > 0 and raw[0] == 'v') return raw[1..];
    return raw;
}

fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    const av = parseVersionParts(a);
    const bv = parseVersionParts(b);
    if (av[0] != bv[0]) return std.math.order(av[0], bv[0]);
    if (av[1] != bv[1]) return std.math.order(av[1], bv[1]);
    return std.math.order(av[2], bv[2]);
}

pub fn isValidVersion(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > max_version_bytes) return false;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, raw, '.');
    while (parts.next()) |part| {
        if (count == 3 or part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
        _ = std.fmt.parseUnsigned(u32, part, 10) catch return false;
        count += 1;
    }
    return count == 3;
}

pub fn isValidRevision(raw: []const u8) bool {
    if (raw.len < min_revision_bytes or raw.len > max_revision_bytes) return false;
    for (raw) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

/// A manifest's `build` as a positive whole number that fits a `u32`, or 0.
fn manifestBuildNumber(value: ?std.json.Value) u32 {
    const raw = value orelse return 0;
    if (raw != .integer) return 0;
    if (raw.integer <= 0 or raw.integer > std.math.maxInt(u32)) return 0;
    return @intCast(raw.integer);
}

pub fn displayRevision(revision: []const u8) ?[]const u8 {
    if (!isValidRevision(revision)) return null;
    return revision[0..display_revision_bytes];
}

fn parseVersionParts(raw: []const u8) [3]u32 {
    var values = [_]u32{ 0, 0, 0 };
    var parts = std.mem.splitScalar(u8, normalizeVersion(raw), '.');
    for (&values) |*value| {
        const part = parts.next() orelse break;
        value.* = std.fmt.parseUnsigned(u32, part, 10) catch 0;
    }
    return values;
}

pub fn revisionsEqual(full: []const u8, current: []const u8) bool {
    if (std.mem.eql(u8, current, "unknown")) return false;
    const common_len = @min(full.len, current.len);
    if (common_len < min_revision_bytes) return false;
    return std.ascii.eqlIgnoreCase(full[0..common_len], current[0..common_len]);
}

fn shortRevision(revision: []const u8) []const u8 {
    return revision[0..@min(revision.len, 12)];
}

test "CurrentBuild.writeVersionLabel formats stable and dev labels" {
    var buf: [max_version_label_bytes]u8 = undefined;

    const stable: CurrentBuild = .{ .channel = .stable, .version = "0.0.17", .revision = "f1862c5061f5" };
    try std.testing.expectEqualStrings("0.0.17", try stable.writeVersionLabel(&buf));

    const dev_full: CurrentBuild = .{ .channel = .dev, .version = "0.0.17", .revision = "f1862c5061f5" };
    try std.testing.expectEqualStrings("0.0.17-f1862c5 (dev)", try dev_full.writeVersionLabel(&buf));

    const dev_short: CurrentBuild = .{ .channel = .dev, .version = "0.0.17", .revision = "f1862c5" };
    try std.testing.expectEqualStrings("0.0.17-f1862c5 (dev)", try dev_short.writeVersionLabel(&buf));

    for ([_][]const u8{ "unknown", "", "abc123", "123456g" }) |revision| {
        const dev_unresolved: CurrentBuild = .{ .channel = .dev, .version = "0.0.17", .revision = revision };
        try std.testing.expectEqualStrings("0.0.17 (dev)", try dev_unresolved.writeVersionLabel(&buf));
    }

    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, stable.writeVersionLabel(&tiny));
}

test "channel parsing accepts only stable and dev" {
    try std.testing.expectEqual(Channel.stable, Channel.parse("stable").?);
    try std.testing.expectEqual(Channel.dev, Channel.parse("DEV").?);
    try std.testing.expect(Channel.parse("nightly") == null);
}

test "dev manifest creates a bounded immutable target" {
    const alloc = std.testing.allocator;
    var target = try Target.parseDevManifest(
        alloc,
        "{\"version\":\"0.3.62\",\"commit\":\"0123456789abcdef0123456789abcdef01234567\"}",
    );
    defer target.deinit(alloc);

    try std.testing.expectEqual(Channel.dev, target.channel());
    try std.testing.expectEqualStrings("0.3.62", target.version());
    try std.testing.expectEqualStrings(
        "dev/0123456789abcdef0123456789abcdef01234567",
        target.artifactRef(),
    );
    var label_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("dev 0123456789ab", try target.writeDisplayLabel(&label_buf));
}

test "dev manifest rejects malformed and oversized external data" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidManifest,
        Target.parseDevManifest(alloc, "{\"version\":\"0.3.62\",\"commit\":\"../escape\"}"),
    );
    try std.testing.expectError(
        error.InvalidManifest,
        Target.parseDevManifest(alloc, "{\"version\":\"0.3\",\"commit\":\"0123456\"}"),
    );
    try std.testing.expectError(
        error.ManifestTooLarge,
        Target.parseDevManifest(alloc, text_utils.repeat(" ", max_manifest_bytes + 1)),
    );
}

test "stable release ordering rejects older targets and preserves channel switching" {
    const alloc = std.testing.allocator;
    var older = try Target.initStable(alloc, "v0.0.1");
    defer older.deinit(alloc);
    const newer_current = CurrentBuild{
        .channel = .stable,
        .version = "0.0.2",
        .revision = "0123456789ab",
    };

    try std.testing.expect(!older.shouldInstall(newer_current));
    try std.testing.expect(!older.shouldInstall(.{
        .channel = .stable,
        .version = "0.4.5",
        .revision = "0123456789ab",
    }));
    try std.testing.expect(older.shouldInstall(.{
        .channel = .dev,
        .version = "0.0.2",
        .revision = "abcdef012345",
    }));
}

test "target freshness uses version for stable and revision for dev" {
    const alloc = std.testing.allocator;
    var stable = try Target.initStable(alloc, "v0.3.63");
    defer stable.deinit(alloc);
    const stable_current = CurrentBuild{
        .channel = .stable,
        .version = "0.3.62",
        .revision = "0123456789ab",
    };
    try std.testing.expect(stable.shouldInstall(stable_current));

    var dev = try Target.parseDevManifest(
        alloc,
        "{\"version\":\"0.3.62\",\"commit\":\"abcdef0123456789abcdef0123456789abcdef01\"}",
    );
    defer dev.deinit(alloc);
    try std.testing.expect(dev.shouldInstall(stable_current));
    try std.testing.expect(!dev.shouldInstall(.{
        .channel = .dev,
        .version = "0.3.62",
        .revision = "abcdef012345",
    }));
}

test "a dev manifest installs only a higher build number when both builds carry one" {
    const alloc = std.testing.allocator;
    const current: CurrentBuild = .{
        .channel = .dev,
        .version = "0.0.18",
        .revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .build = 100,
    };
    var older = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":99}");
    defer older.deinit(alloc);
    var newer = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"2222222222222222222222222222222222222222\",\"build\":101}");
    defer newer.deinit(alloc);
    var same = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"3333333333333333333333333333333333333333\",\"build\":100}");
    defer same.deinit(alloc);

    // An older or equal build never replaces the running one, even with a
    // different commit: a stale manifest cannot downgrade fx.
    try std.testing.expect(!older.shouldInstall(current));
    try std.testing.expect(!same.shouldInstall(current));
    try std.testing.expect(newer.shouldInstall(current));
    try std.testing.expectEqual(@as(u32, 101), newer.build());
}

test "a dev manifest without a build number cannot downgrade a numbered build, and unnumbered builds reject lower versions" {
    const alloc = std.testing.allocator;
    var unnumbered = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\"}");
    defer unnumbered.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 0), unnumbered.build());
    const numbered_build: CurrentBuild = .{ .channel = .dev, .version = "0.0.18", .revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .build = 100 };
    try std.testing.expect(!unnumbered.shouldInstall(numbered_build));

    var numbered = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":7}");
    defer numbered.deinit(alloc);
    const unnumbered_build: CurrentBuild = .{ .channel = .dev, .version = "0.0.18", .revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" };
    try std.testing.expect(numbered.shouldInstall(unnumbered_build));
    const same_commit: CurrentBuild = .{ .channel = .dev, .version = "0.0.18", .revision = "1111111111111111111111111111111111111111" };
    try std.testing.expect(!numbered.shouldInstall(same_commit));
    var lower = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.17\",\"commit\":\"2222222222222222222222222222222222222222\",\"build\":7}");
    defer lower.deinit(alloc);
    try std.testing.expect(!lower.shouldInstall(unnumbered_build));
}

test "a dev manifest ignores a build number that is not a positive whole number" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\"12\"", "0", "-3", "1.5", "4294967296", "null" }) |raw| {
        const bytes = try std.mem.concat(alloc, u8, &.{ "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":", raw, "}" });
        defer alloc.free(bytes);
        var target = try Target.parseDevManifest(alloc, bytes);
        defer target.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 0), target.build());
    }
}

test "a dev manifest keeps the largest u32 build number and ignores one past i64" {
    const alloc = std.testing.allocator;
    var largest = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":4294967295}");
    defer largest.deinit(alloc);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), largest.build());

    var past_i64 = try Target.parseDevManifest(alloc, "{\"version\":\"0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":9223372036854775808}");
    defer past_i64.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 0), past_i64.build());
}

/// The most bytes of an input that `fuzzDevManifest` reads. A saved input past it
/// reads as empty.
const dev_manifest_buffer_bytes = max_manifest_bytes + 64;

fn fuzzDevManifest(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [dev_manifest_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var target = Target.parseDevManifest(alloc, bytes) catch |err| switch (err) {
        error.ManifestTooLarge => return std.testing.expect(bytes.len > max_manifest_bytes),
        error.InvalidManifest => return std.testing.expect(bytes.len <= max_manifest_bytes),
        else => return err,
    };
    defer target.deinit(alloc);
    // What parses is a dev target whose parts a download path can use as is.
    try std.testing.expect(bytes.len <= max_manifest_bytes);
    const dev = target.dev;
    try std.testing.expect(isValidVersion(dev.version));
    try std.testing.expect(isValidRevision(dev.revision));
    try std.testing.expect(std.mem.startsWith(u8, dev.artifact_ref, "dev/"));
    try std.testing.expectEqualStrings(dev.revision, dev.artifact_ref["dev/".len..]);
}

fn fuzzStableTarget(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_latest_version_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var target = Target.initStable(alloc, bytes) catch |err| switch (err) {
        error.InvalidVersion => return,
        else => return err,
    };
    defer target.deinit(alloc);
    // What parses is a stable target whose artifact path is the trimmed text,
    // made only of digits and dots after an optional leading `v`.
    const stable = target.stable;
    // Checked apart from isValidVersion, so a broken range check still fails
    // here: three parts, each a whole number that fits a u32.
    var parts = std.mem.splitScalar(u8, stable.version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        try std.testing.expect(part.len > 0);
        _ = try std.fmt.parseUnsigned(u32, part, 10);
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings(std.mem.trim(u8, bytes, " \t\r\n"), stable.artifact_ref);
    try std.testing.expectEqualStrings(normalizeVersion(stable.artifact_ref), stable.version);
    for (stable.artifact_ref, 0..) |byte, i| {
        try std.testing.expect(std.ascii.isDigit(byte) or byte == '.' or (i == 0 and byte == 'v'));
    }
}

test "a stable latest.txt parses into a safe target or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzStableTarget, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "v0.0.18\n",
            "0.3.62",
            " \tv1.2.3\r\n",
            "v4294967295.0.0",
            "v4294967296.0.0",
            "vv1.2.3",
            "v1.2",
            "../v1.2.3",
            "\xff\x00",
        }) ++ @import("fuzz_corpus").stable_target.*),
    });
}

test "every saved input of the stable_target fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").stable_target, max_latest_version_bytes);
}

test "a dev manifest parses into a safe target or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDevManifest, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":\"0.3.62\",\"commit\":\"0123456789abcdef0123456789abcdef01234567\"}",
            "{\"version\":\"v0.0.18\",\"commit\":\"1111111111111111111111111111111111111111\",\"build\":4294967295}",
            "{\"version\":\"0.0.18\",\"commit\":\"\\u0031111111\",\"build\":9223372036854775808}",
            "{\"version\":\"0.3.62\",\"commit\":\"../escape\"}",
            "[\"0.3.62\"]",
            "{\"version\":",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").dev_manifest.*),
    });
}

test "every saved input of the dev_manifest fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").dev_manifest, dev_manifest_buffer_bytes);
}
