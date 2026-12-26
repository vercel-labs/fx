const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const list_window = @import("../shared/list_window.zig");
const packed_blob = @import("../shared/packed_blob.zig");

/// A completion for a command's arguments that only the running app knows,
/// such as a server name.
pub const ArgumentCompletion = struct {
    /// The whole input it completes to, such as "/mcp show context7".
    full: []const u8,
    description: ?[]const u8 = null,
    /// Selected, the whole row is drawn selected, its description included,
    /// as the agent list draws its rows. Otherwise the description stays dim.
    select_description: bool = false,
};

/// The release that stops taking the older spellings that still work with a
/// warning: `toolbox` and `direct` for `tool_placement` values typed on the
/// command line, in `--tool-placement`, `fx config set`, and `fx ask
/// --config`. A settings file keeps them forever (RULES.md R3.5).
/// `scripts/check_cli_shape.py` fails once fx's version reaches it.
pub const old_spelling_removal = "0.0.24";

const Allocator = std.mem.Allocator;

pub const TopLevelKind = enum {
    help,
    ask,
    acp,
    pr,
    issue,
    login,
    logout,
    status,
    permissions,
    mcp,
    slack,
    models,
    provider,
    doctor,
    teams,
    session,
    sessions,
    @"resume",
    credits,
    usage,
    upgrade,
    replay,
    workspace,
    config,
    theme,
    completion,
    hook,
};

pub const SlashKind = enum {
    quit,
    clear_screen,
    new_session,
    launch_instance,
    close_instance,
    show_agents,
    reset_session,
    resume_session,
    rename_session,
    fork_session,
    help,
    login,
    logout,
    provider,
    status,
    image,
    images,
    model,
    effort,
    permissions,
    allowlist,
    stats,
    usage,
    undo,
    mcp,
    hook,
    trust,
    skills,
    copy,
    feedback,
    trace,
    compact,
    settings,
    credits,
    paste,
    fast,
    ultrafast,
    statusline,
    notifications,
    theme,
    workspace,
    shell,
    sandbox,
    monitor,
    version,
};

pub const OptionDoc = struct {
    flag: []const u8,
    description: []const u8,
    /// Set for a removed spelling: help omits it, and the parser rejects it
    /// with this hint, such as "use --resume <id>".
    replacement: ?[]const u8 = null,
    /// Help omits it, but the parser still reads it, such as `--connect`.
    hidden: bool = false,
    /// The fixed values the flag takes, which `fx completion` offers. A value
    /// written in the flag itself, such as `--period <today|7d|month>`, needs no
    /// list here. Leave it empty for free-form values.
    values: []const []const u8 = &.{},
};

/// A word that may follow a command, such as `set` in `fx config set`. Help
/// lists these under "Commands:", and `fx completion` offers them.
pub const SubcommandDoc = struct {
    /// The word, then its arguments as help shows them: `set <key> <value>`.
    /// A `<key>` right after the word means the next argument is a setting
    /// key, which completion offers.
    usage: []const u8,
    description: []const u8,
    /// Words that may follow this one, such as `install` after `slack`.
    subcommands: []const SubcommandDoc = &.{},
    /// The flags this word takes. Completion offers these, not the
    /// command's, after the word.
    options: []const OptionDoc = &.{},
    /// The `<key>` is one `fx config set` changes, so completion offers only
    /// those keys.
    settable_key: bool = false,
    /// Short words that run the same job, such as `ls` for `list`. Help and
    /// completion show only the full word.
    aliases: []const []const u8 = &.{},

    /// The word itself: `set` in `set <key> <value>`.
    pub fn name(self: SubcommandDoc) []const u8 {
        const end = std.mem.findScalar(u8, self.usage, ' ') orelse self.usage.len;
        return self.usage[0..end];
    }

    /// Whether `word` names this subcommand, by its word or an alias.
    pub fn matches(self: SubcommandDoc, word: []const u8) bool {
        if (std.mem.eql(u8, word, self.name())) return true;
        for (self.aliases) |alias| {
            if (std.mem.eql(u8, word, alias)) return true;
        }
        return false;
    }

    /// Whether the argument after the word is a setting key.
    pub fn takesSettingKey(self: SubcommandDoc) bool {
        const rest = self.usage[self.name().len..];
        return std.mem.startsWith(u8, rest, " <key>");
    }
};

pub const TopLevelSpec = struct {
    kind: TopLevelKind,
    token: []const u8,
    aliases: []const []const u8 = &.{},
    usage: []const u8,
    summary: []const u8,
    options: []const OptionDoc = &.{},
    /// The words that may follow the command, listed under "Commands:".
    subcommands: []const SubcommandDoc = &.{},
    details: []const []const u8 = &.{},
    hidden_from_top_level_help: bool = false,
    /// The name help shows after `fx `, when it isn't `token`: a command
    /// reached only through an alias, such as `--resume`.
    help_title: ?[]const u8 = null,
};

pub const TopLevelHelpEntry = struct {
    kind: ?TopLevelKind = null,
    usage: []const u8,
    summary: ?[]const u8 = null,
};

pub const TopLevelHelpGroup = struct {
    entries: []const TopLevelHelpEntry,
};

pub const TopLevelFlag = struct {
    usage: []const u8,
    description: []const u8,
};

pub const TopLevelExample = struct {
    command: []const u8,
    description: []const u8,
};

pub const TopLevelResource = struct {
    label: []const u8,
    value: []const u8,
    link: bool = false,
};

pub const PackedSpan = struct {
    off: u16 = null_offset,
    len: u16 = 0,

    pub const null_offset: u16 = std.math.maxInt(u16);

    pub fn isNull(self: PackedSpan) bool {
        return self.off == null_offset;
    }

    pub fn slice(self: PackedSpan, blob: []const u8) []const u8 {
        if (self.len == 0) return "";
        return blob[self.off..][0..self.len];
    }

    pub fn optional(self: PackedSpan, blob: []const u8) ?[]const u8 {
        if (self.off == null_offset) return null;
        return self.slice(blob);
    }
};

pub const PackedWordIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *PackedWordIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len = self.bytes[self.offset];
        self.offset += 1;
        const word = self.bytes[self.offset..][0..len];
        self.offset += len;
        return word;
    }
};

pub const PackedLineIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *PackedLineIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len: usize = @as(usize, self.bytes[self.offset]) | (@as(usize, self.bytes[self.offset + 1]) << 8);
        self.offset += 2;
        const line = self.bytes[self.offset..][0..len];
        self.offset += len;
        return line;
    }
};

fn packedWordsLen(comptime words: anytype) usize {
    @setEvalBranchQuota(50_000);
    comptime var total: usize = 0;
    inline for (words) |word| {
        if (word.len > std.math.maxInt(u8)) @compileError("packed word exceeds u8");
        total += 1 + word.len;
    }
    return total;
}

fn packWords(comptime words: anytype) [packedWordsLen(words)]u8 {
    @setEvalBranchQuota(100_000);
    var result: [packedWordsLen(words)]u8 = undefined;
    comptime var offset: usize = 0;
    inline for (words) |word| {
        result[offset] = word.len;
        offset += 1;
        @memcpy(result[offset..][0..word.len], word);
        offset += word.len;
    }
    return result;
}

fn internBytes(buf: []u8, len: *usize, bytes: []const u8) PackedSpan {
    if (bytes.len == 0) return .{ .off = 0, .len = 0 };
    if (bytes.len > std.math.maxInt(u16)) @compileError("packed span exceeds u16");
    if (std.mem.find(u8, buf[0..len.*], bytes)) |existing| {
        return .{ .off = @intCast(existing), .len = @intCast(bytes.len) };
    }
    const off = len.*;
    if (off + bytes.len >= PackedSpan.null_offset) @compileError("packed command pool exceeds u16");
    @memcpy(buf[off..][0..bytes.len], bytes);
    len.* = off + bytes.len;
    return .{ .off = @intCast(off), .len = @intCast(bytes.len) };
}

fn internOptionalBytes(buf: []u8, len: *usize, maybe: ?[]const u8) PackedSpan {
    const bytes = maybe orelse return .{};
    return internBytes(buf, len, bytes);
}

fn internWordSlice(buf: []u8, len: *usize, words: []const []const u8) PackedSpan {
    if (words.len == 0) return .{ .off = 0, .len = 0 };
    var total: usize = 0;
    for (words) |w| {
        if (w.len > std.math.maxInt(u8)) @compileError("packed word exceeds u8");
        total += 1 + w.len;
    }
    var tmp: [4096]u8 = undefined;
    if (total > tmp.len) @compileError("packed word slice exceeds staging buffer");
    var pos: usize = 0;
    for (words) |w| {
        tmp[pos] = @intCast(w.len);
        pos += 1;
        @memcpy(tmp[pos..][0..w.len], w);
        pos += w.len;
    }
    return internBytes(buf, len, tmp[0..total]);
}

fn internLineSlice(buf: []u8, len: *usize, lines: []const []const u8) PackedSpan {
    if (lines.len == 0) return .{ .off = 0, .len = 0 };
    var total: usize = 0;
    for (lines) |line| {
        if (line.len > std.math.maxInt(u16)) @compileError("packed line exceeds u16");
        total += 2 + line.len;
    }
    var tmp: [16384]u8 = undefined;
    if (total > tmp.len) @compileError("packed line slice exceeds staging buffer");
    var pos: usize = 0;
    for (lines) |line| {
        tmp[pos] = @intCast(line.len & 0xff);
        tmp[pos + 1] = @intCast((line.len >> 8) & 0xff);
        pos += 2;
        @memcpy(tmp[pos..][0..line.len], line);
        pos += line.len;
    }
    return internBytes(buf, len, tmp[0..total]);
}

const PackedOption = struct {
    flag: PackedSpan,
    description: PackedSpan,
    replacement: PackedSpan,
    values: PackedSpan,
    hidden: bool,

    pub fn eql(a: PackedOption, b: PackedOption) bool {
        return a.flag.off == b.flag.off and a.flag.len == b.flag.len and
            a.description.off == b.description.off and a.description.len == b.description.len and
            a.replacement.off == b.replacement.off and a.replacement.len == b.replacement.len and
            a.values.off == b.values.off and a.values.len == b.values.len and
            a.hidden == b.hidden;
    }
};

fn emptyBlob() []const u8 {
    return "";
}

pub const PackedOptionList = struct {
    blob_fn: *const fn () []const u8 = emptyBlob,
    items: []const PackedOption = &.{},

    pub const empty: PackedOptionList = .{};

    pub fn len(self: PackedOptionList) usize {
        return self.items.len;
    }

    pub noinline fn flag(self: PackedOptionList, index: usize) []const u8 {
        return self.items[index].flag.slice(self.blob_fn());
    }

    pub noinline fn description(self: PackedOptionList, index: usize) []const u8 {
        return self.items[index].description.slice(self.blob_fn());
    }

    pub noinline fn replacement(self: PackedOptionList, index: usize) ?[]const u8 {
        return self.items[index].replacement.optional(self.blob_fn());
    }

    pub noinline fn valuesBytes(self: PackedOptionList, index: usize) []const u8 {
        return self.items[index].values.slice(self.blob_fn());
    }

    pub fn hidden(self: PackedOptionList, index: usize) bool {
        return self.items[index].hidden;
    }
};

fn rawOptionsBytes(comptime docs: []const OptionDoc) usize {
    var total: usize = 0;
    for (docs) |doc| {
        total += doc.flag.len + doc.description.len;
        if (doc.replacement) |r| total += r.len;
        for (doc.values) |v| total += 1 + v.len;
    }
    return total;
}

pub fn packOptions(comptime docs: []const OptionDoc) PackedOptionList {
    if (docs.len == 0) return .empty;
    const Storage = comptime blk: {
        @setEvalBranchQuota(2_000_000);
        const cap = @max(rawOptionsBytes(docs), 1);
        var buf: [cap]u8 = undefined;
        var used: usize = 0;
        var items: [docs.len]PackedOption = undefined;
        for (docs, 0..) |doc, i| {
            items[i] = .{
                .flag = internBytes(&buf, &used, doc.flag),
                .description = internBytes(&buf, &used, doc.description),
                .replacement = internOptionalBytes(&buf, &used, doc.replacement),
                .values = internWordSlice(&buf, &used, doc.values),
                .hidden = doc.hidden,
            };
        }
        const final_blob = buf[0..used].*;
        const final_items = items;
        break :blk struct {
            const Blob = packed_blob.LazyBlob(&final_blob);
            const list = final_items;
        };
    };
    return .{ .blob_fn = Storage.Blob.get, .items = &Storage.list };
}

pub const PackedSubcommand = struct {
    usage: PackedSpan,
    description: PackedSpan,
    subcommands_start: u16,
    options_start: u16,
    subcommands_len: u8,
    options_len: u8,
    settable_key: bool,

    pub fn name(self: PackedSubcommand, blob: []const u8) []const u8 {
        const usage = self.usage.slice(blob);
        const end = std.mem.findScalar(u8, usage, ' ') orelse usage.len;
        return usage[0..end];
    }

    pub fn takesSettingKey(self: PackedSubcommand, blob: []const u8) bool {
        const usage = self.usage.slice(blob);
        const rest = usage[self.name(blob).len..];
        return std.mem.startsWith(u8, rest, " <key>");
    }
};

const PackedTopLevelSpec = struct {
    token: PackedSpan,
    aliases: PackedSpan,
    usage: PackedSpan,
    summary: PackedSpan,
    help_title: PackedSpan,
    details: PackedSpan,
    options_start: u16,
    subcommands_start: u16,
    options_len: u8,
    subcommands_len: u8,
    kind: TopLevelKind,
    hidden_from_top_level_help: bool,
};

const PackedHelpEntry = struct {
    usage: PackedSpan,
    summary: PackedSpan,
    kind: ?TopLevelKind,
};

const PackedHelpGroup = struct {
    entries_start: u16,
    entries_len: u8,
};

pub const PackedFlag = struct {
    usage: PackedSpan,
    description: PackedSpan,
};

const PackedExample = struct {
    command: PackedSpan,
    description: PackedSpan,
};

const PackedResource = struct {
    label: PackedSpan,
    value: PackedSpan,
    link: bool,
};

const TopLevelRegistrySpec = struct {
    specs: []const TopLevelSpec = &.{},
    description: []const u8,
    interactive_hint: []const u8,
    help_groups: []const TopLevelHelpGroup = &.{},
    flags: []const TopLevelFlag = &.{},
    examples: []const TopLevelExample = &.{},
    notes: []const []const u8 = &.{},
    resources: []const TopLevelResource = &.{},
};

pub const PackedRange = struct {
    start: u16,
    len: u8,
};

pub const TopLevelRegistry = struct {
    /// Uncompressed dispatch blob holding only command tokens and aliases,
    /// so CLI token dispatch never decompresses help text.
    blob: []const u8 = "",
    help_blob_fn: *const fn () []const u8 = emptyBlob,
    specs: []const PackedTopLevelSpec = &.{},
    options: []const PackedOption = &.{},
    subcommands: []const PackedSubcommand = &.{},
    help_entries: []const PackedHelpEntry = &.{},
    help_groups: []const PackedHelpGroup = &.{},
    flags: []const PackedFlag = &.{},
    examples: []const PackedExample = &.{},
    resources: []const PackedResource = &.{},
    description: PackedSpan = .{ .off = 0, .len = 0 },
    interactive_hint: PackedSpan = .{ .off = 0, .len = 0 },
    notes: PackedSpan = .{ .off = 0, .len = 0 },
    exclude_child_cooperation: bool = false,

    pub noinline fn helpBlob(self: TopLevelRegistry) []const u8 {
        return self.help_blob_fn();
    }

    pub fn fromSpec(comptime spec: TopLevelRegistrySpec) TopLevelRegistry {
        return packCatalog(spec, .{}).registry;
    }

    /// The registry without `fx session current` and `fx session info`, as
    /// help and completion show it while the `child_cooperation` experiment is
    /// off.
    pub fn withoutChildCooperation(self: TopLevelRegistry) TopLevelRegistry {
        var copy = self;
        copy.exclude_child_cooperation = true;
        return copy;
    }

    pub fn specOptions(self: TopLevelRegistry, spec: PackedTopLevelSpec) PackedOptionList {
        return .{ .blob_fn = self.help_blob_fn, .items = self.options[spec.options_start..][0..spec.options_len] };
    }

    pub fn specSubcommands(self: TopLevelRegistry, spec: PackedTopLevelSpec) []const PackedSubcommand {
        var subcommands = self.subcommands[spec.subcommands_start..][0..spec.subcommands_len];
        // `current`, `info`, and `status` are the session command's last
        // subcommands, so leaving them out takes no copy.
        if (self.exclude_child_cooperation and spec.kind == .session) {
            const help_blob = self.helpBlob();
            while (subcommands.len > 0) {
                const last = subcommands[subcommands.len - 1].name(help_blob);
                if (!std.mem.eql(u8, last, "current") and !std.mem.eql(u8, last, "info") and !std.mem.eql(u8, last, "status")) break;
                subcommands = subcommands[0 .. subcommands.len - 1];
            }
        }
        return subcommands;
    }

    pub fn subcommandOptions(self: TopLevelRegistry, sub: PackedSubcommand) PackedOptionList {
        return .{ .blob_fn = self.help_blob_fn, .items = self.options[sub.options_start..][0..sub.options_len] };
    }

    pub fn subcommandChildren(self: TopLevelRegistry, sub: PackedSubcommand) []const PackedSubcommand {
        return self.subcommands[sub.subcommands_start..][0..sub.subcommands_len];
    }

    pub fn helpGroupEntries(self: TopLevelRegistry, group: PackedHelpGroup) []const PackedHelpEntry {
        return self.help_entries[group.entries_start..][0..group.entries_len];
    }

    pub fn optionRange(self: TopLevelRegistry, range: PackedRange) PackedOptionList {
        return .{ .blob_fn = self.help_blob_fn, .items = self.options[range.start..][0..range.len] };
    }
};

fn countSubcommandsRecursive(comptime subs: []const SubcommandDoc) struct { subcommands: usize, options: usize, bytes: usize } {
    var s: usize = subs.len;
    var o: usize = 0;
    var b: usize = 0;
    for (subs) |sub| {
        b += sub.usage.len + sub.description.len;
        o += sub.options.len;
        b += rawOptionsBytes(sub.options);
        const child = countSubcommandsRecursive(sub.subcommands);
        s += child.subcommands;
        o += child.options;
        b += child.bytes;
    }
    return .{ .subcommands = s, .options = o, .bytes = b };
}

fn catalogCapacity(comptime spec: TopLevelRegistrySpec, comptime extra_options: anytype) struct {
    bytes: usize,
    options: usize,
    subcommands: usize,
    help_entries: usize,
} {
    var bytes: usize = spec.description.len + spec.interactive_hint.len;
    var options: usize = 0;
    var subcommands: usize = 0;
    var help_entries: usize = 0;

    for (spec.specs) |item| {
        bytes += item.token.len + item.usage.len + item.summary.len;
        if (item.help_title) |t| bytes += t.len;
        for (item.aliases) |a| bytes += 1 + a.len;
        for (item.details) |d| bytes += 2 + d.len;
        options += item.options.len;
        bytes += rawOptionsBytes(item.options);
        const sub = countSubcommandsRecursive(item.subcommands);
        subcommands += sub.subcommands;
        options += sub.options;
        bytes += sub.bytes;
    }
    for (spec.help_groups) |g| {
        help_entries += g.entries.len;
        for (g.entries) |e| {
            bytes += e.usage.len;
            if (e.summary) |s| bytes += s.len;
        }
    }
    for (spec.flags) |f| bytes += f.usage.len + f.description.len;
    for (spec.examples) |e| bytes += e.command.len + e.description.len;
    for (spec.notes) |n| bytes += 2 + n.len;
    for (spec.resources) |r| bytes += r.label.len + r.value.len;
    inline for (@typeInfo(@TypeOf(extra_options)).@"struct".field_names) |field_name| {
        const list: []const OptionDoc = @field(extra_options, field_name);
        options += list.len;
        bytes += rawOptionsBytes(list);
    }
    return .{
        .bytes = @max(bytes, 1),
        .options = @max(options, 1),
        .subcommands = @max(subcommands, 1),
        .help_entries = @max(help_entries, 1),
    };
}

fn ExtraRangesType(comptime Extra: type) type {
    const names = @typeInfo(Extra).@"struct".field_names;
    const types: [names.len]type = @splat(PackedRange);
    return @Struct(.auto, null, names, &types, &@splat(.{}));
}

pub fn packCatalog(
    comptime spec: TopLevelRegistrySpec,
    comptime extra_options: anytype,
) struct { registry: TopLevelRegistry, extra: ExtraRangesType(@TypeOf(extra_options)) } {
    const Extra = @TypeOf(extra_options);
    const ExtraRanges = ExtraRangesType(Extra);
    const built = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        const cap = catalogCapacity(spec, extra_options);
        var dispatch_buf: [cap.bytes]u8 = undefined;
        var dispatch_len: usize = 0;
        var blob_buf: [cap.bytes]u8 = undefined;
        var blob_len: usize = 0;
        var opt_buf: [cap.options]PackedOption = undefined;
        var opt_len: usize = 0;
        var sub_buf: [cap.subcommands]PackedSubcommand = undefined;
        var sub_len: usize = 0;
        var he_buf: [cap.help_entries]PackedHelpEntry = undefined;
        var he_len: usize = 0;

        const helper = struct {
            fn internOptionList(
                b: []u8,
                bl: *usize,
                o: []PackedOption,
                ol: *usize,
                docs: []const OptionDoc,
            ) PackedRange {
                if (docs.len == 0) return .{ .start = 0, .len = 0 };
                if (docs.len > std.math.maxInt(u8)) @compileError("option list exceeds u8");
                var packed_tmp: [255]PackedOption = undefined;
                for (docs, 0..) |doc, i| {
                    packed_tmp[i] = .{
                        .flag = internBytes(b, bl, doc.flag),
                        .description = internBytes(b, bl, doc.description),
                        .replacement = internOptionalBytes(b, bl, doc.replacement),
                        .values = internWordSlice(b, bl, doc.values),
                        .hidden = doc.hidden,
                    };
                }
                // Deduplicate identical contiguous option ranges.
                if (ol.* >= docs.len) {
                    var start: usize = 0;
                    while (start + docs.len <= ol.*) : (start += 1) {
                        var all_eq = true;
                        for (0..docs.len) |j| {
                            if (!o[start + j].eql(packed_tmp[j])) {
                                all_eq = false;
                                break;
                            }
                        }
                        if (all_eq) return .{ .start = @intCast(start), .len = @intCast(docs.len) };
                    }
                }
                const start = ol.*;
                if (start + docs.len > std.math.maxInt(u16)) @compileError("packed options exceed u16");
                for (0..docs.len) |j| o[start + j] = packed_tmp[j];
                ol.* = start + docs.len;
                return .{ .start = @intCast(start), .len = @intCast(docs.len) };
            }

            fn internSubcommands(
                b: []u8,
                bl: *usize,
                o: []PackedOption,
                ol: *usize,
                s: []PackedSubcommand,
                sl: *usize,
                subs: []const SubcommandDoc,
            ) PackedRange {
                if (subs.len == 0) return .{ .start = 0, .len = 0 };
                if (subs.len > std.math.maxInt(u8)) @compileError("subcommand list exceeds u8");
                const start = sl.*;
                if (start + subs.len > std.math.maxInt(u16)) @compileError("packed subcommands exceed u16");
                sl.* = start + subs.len;
                for (subs, 0..) |sub, i| {
                    const child_range = internSubcommands(b, bl, o, ol, s, sl, sub.subcommands);
                    const opt_range = internOptionList(b, bl, o, ol, sub.options);
                    s[start + i] = .{
                        .usage = internBytes(b, bl, sub.usage),
                        .description = internBytes(b, bl, sub.description),
                        .subcommands_start = child_range.start,
                        .options_start = opt_range.start,
                        .subcommands_len = child_range.len,
                        .options_len = opt_range.len,
                        .settable_key = sub.settable_key,
                    };
                }
                return .{ .start = @intCast(start), .len = @intCast(subs.len) };
            }
        };

        var specs_arr: [spec.specs.len]PackedTopLevelSpec = undefined;
        for (spec.specs, 0..) |item, i| {
            const opt_range = helper.internOptionList(&blob_buf, &blob_len, &opt_buf, &opt_len, item.options);
            const sub_range = helper.internSubcommands(&blob_buf, &blob_len, &opt_buf, &opt_len, &sub_buf, &sub_len, item.subcommands);
            specs_arr[i] = .{
                .token = internBytes(&dispatch_buf, &dispatch_len, item.token),
                .aliases = internWordSlice(&dispatch_buf, &dispatch_len, item.aliases),
                .usage = internBytes(&blob_buf, &blob_len, item.usage),
                .summary = internBytes(&blob_buf, &blob_len, item.summary),
                .help_title = internOptionalBytes(&blob_buf, &blob_len, item.help_title),
                .details = internLineSlice(&blob_buf, &blob_len, item.details),
                .options_start = opt_range.start,
                .subcommands_start = sub_range.start,
                .options_len = opt_range.len,
                .subcommands_len = sub_range.len,
                .kind = item.kind,
                .hidden_from_top_level_help = item.hidden_from_top_level_help,
            };
        }

        var hg_arr: [spec.help_groups.len]PackedHelpGroup = undefined;
        for (spec.help_groups, 0..) |group, i| {
            const start = he_len;
            if (group.entries.len > std.math.maxInt(u8)) @compileError("help group exceeds u8");
            for (group.entries) |entry| {
                he_buf[he_len] = .{
                    .usage = internBytes(&blob_buf, &blob_len, entry.usage),
                    .summary = internOptionalBytes(&blob_buf, &blob_len, entry.summary),
                    .kind = entry.kind,
                };
                he_len += 1;
            }
            hg_arr[i] = .{ .entries_start = @intCast(start), .entries_len = @intCast(group.entries.len) };
        }

        var flags_arr: [spec.flags.len]PackedFlag = undefined;
        for (spec.flags, 0..) |f, i| {
            flags_arr[i] = .{
                .usage = internBytes(&blob_buf, &blob_len, f.usage),
                .description = internBytes(&blob_buf, &blob_len, f.description),
            };
        }

        var examples_arr: [spec.examples.len]PackedExample = undefined;
        for (spec.examples, 0..) |e, i| {
            examples_arr[i] = .{
                .command = internBytes(&blob_buf, &blob_len, e.command),
                .description = internBytes(&blob_buf, &blob_len, e.description),
            };
        }

        var resources_arr: [spec.resources.len]PackedResource = undefined;
        for (spec.resources, 0..) |r, i| {
            resources_arr[i] = .{
                .label = internBytes(&blob_buf, &blob_len, r.label),
                .value = internBytes(&blob_buf, &blob_len, r.value),
                .link = r.link,
            };
        }

        const desc_span = internBytes(&blob_buf, &blob_len, spec.description);
        const hint_span = internBytes(&blob_buf, &blob_len, spec.interactive_hint);
        const notes_span = internLineSlice(&blob_buf, &blob_len, spec.notes);

        var extra_ranges: ExtraRanges = undefined;
        for (@typeInfo(Extra).@"struct".field_names) |field_name| {
            const list: []const OptionDoc = @field(extra_options, field_name);
            @field(extra_ranges, field_name) = helper.internOptionList(&blob_buf, &blob_len, &opt_buf, &opt_len, list);
        }

        const final_dispatch_blob = dispatch_buf[0..dispatch_len].*;
        const final_blob = blob_buf[0..blob_len].*;
        const final_opts = opt_buf[0..opt_len].*;
        const final_subs = sub_buf[0..sub_len].*;
        const final_he = he_buf[0..he_len].*;
        const final_specs = specs_arr;
        const final_hg = hg_arr;
        const final_flags = flags_arr;
        const final_examples = examples_arr;
        const final_resources = resources_arr;
        const final_extra = extra_ranges;
        break :blk struct {
            const dispatch_blob = final_dispatch_blob;
            const HelpBlob = packed_blob.LazyBlob(&final_blob);
            const specs = final_specs;
            const options = final_opts;
            const subcommands = final_subs;
            const help_entries = final_he;
            const help_groups = final_hg;
            const flags = final_flags;
            const examples = final_examples;
            const resources = final_resources;
            const description = desc_span;
            const interactive_hint = hint_span;
            const notes = notes_span;
            const extra = final_extra;
        };
    };

    return .{
        .registry = .{
            .blob = &built.dispatch_blob,
            .help_blob_fn = built.HelpBlob.get,
            .specs = &built.specs,
            .options = &built.options,
            .subcommands = &built.subcommands,
            .help_entries = &built.help_entries,
            .help_groups = &built.help_groups,
            .flags = &built.flags,
            .examples = &built.examples,
            .resources = &built.resources,
            .description = built.description,
            .interactive_hint = built.interactive_hint,
            .notes = built.notes,
        },
        .extra = built.extra,
    };
}

pub const SlashPresentationCategory = enum {
    general,
    session,
    account,
    model,
    appearance,
    security,
    workspace,
    media,
    agents,
    extensions,
    product,

    pub fn label(self: SlashPresentationCategory) []const u8 {
        return switch (self) {
            .general => "General",
            .session => "Session",
            .account => "Account",
            .model => "Model",
            .appearance => "Appearance",
            .security => "Security",
            .workspace => "Workspace",
            .media => "Media",
            .agents => "Agents",
            .extensions => "Extensions",
            .product => "Product",
        };
    }
};

/// What `/compact` and `/rename` do, as the slash command menu says it. ACP
/// clients and `fx status --json` show them with a capital letter
/// (`output_contracts.StatusSnapshot.native_acp_commands`).
pub const compact_description = "summarize context into a fresh window";
pub const rename_description = "rename the session, or name it again from recent messages";

pub const SlashSpec = struct {
    kind: SlashKind,
    command: []const u8,
    aliases: []const []const u8 = &.{},
    show_aliases_in_completion: bool = true,
    help_entry: ?[]const u8 = null,
    completion_description: ?[]const u8 = null,
    presentation_category: ?SlashPresentationCategory = null,
    show_in_welcome: bool = false,
    has_args: bool = false,
    /// The command does nothing useful without an argument, so choosing it
    /// from the slash menu with Enter types it and waits for the argument
    /// instead of running it bare.
    requires_args: bool = false,
    accepts_payload: bool = false,
    requires_prompt_credential: bool = false,
};

pub const PackedSlashSpec = struct {
    command: PackedSpan,
    aliases: PackedSpan,
    help_entry: PackedSpan,
    completion_description: PackedSpan,
    kind: SlashKind,
    presentation_category: ?SlashPresentationCategory,
    show_aliases_in_completion: bool,
    show_in_welcome: bool,
    has_args: bool,
    requires_args: bool,
    accepts_payload: bool,
    requires_prompt_credential: bool,
};

fn rawSlashBytes(comptime specs: []const SlashSpec) usize {
    var total: usize = 0;
    for (specs) |spec| {
        total += spec.command.len;
        for (spec.aliases) |a| total += 1 + a.len;
        if (spec.help_entry) |h| total += h.len;
        if (spec.completion_description) |d| total += d.len;
    }
    return total;
}

const max_argument_groups = 3;

pub const SlashRegistry = struct {
    pub const Match = struct {
        command: *const PackedSlashSpec,
        token: []const u8,
    };

    blob_fn: *const fn () []const u8 = emptyBlob,
    commands: []const PackedSlashSpec = &.{},
    hide_monitor: bool = false,
    /// Argument completions the app supplies at run time, one group per
    /// command, such as `/mcp`'s and `/launch`'s. An empty group is unused.
    argument_groups: [max_argument_groups][]const ArgumentCompletion = @splat(&.{}),

    pub fn fromSpecs(comptime specs: []const SlashSpec) SlashRegistry {
        if (specs.len == 0) return .{};
        const Storage = comptime blk: {
            @setEvalBranchQuota(2_000_000);
            const cap = @max(rawSlashBytes(specs), 1);
            var buf: [cap]u8 = undefined;
            var used: usize = 0;
            var items: [specs.len]PackedSlashSpec = undefined;
            for (specs, 0..) |spec, i| {
                items[i] = .{
                    .command = internBytes(&buf, &used, spec.command),
                    .aliases = internWordSlice(&buf, &used, spec.aliases),
                    .help_entry = internOptionalBytes(&buf, &used, spec.help_entry),
                    .completion_description = internOptionalBytes(&buf, &used, spec.completion_description),
                    .kind = spec.kind,
                    .presentation_category = spec.presentation_category,
                    .show_aliases_in_completion = spec.show_aliases_in_completion,
                    .show_in_welcome = spec.show_in_welcome,
                    .has_args = spec.has_args,
                    .requires_args = spec.requires_args,
                    .accepts_payload = spec.accepts_payload,
                    .requires_prompt_credential = spec.requires_prompt_credential,
                };
            }
            const final_blob = buf[0..used].*;
            const final_items = items;
            break :blk struct {
                const Blob = packed_blob.LazyBlob(&final_blob);
                const list = final_items;
            };
        };
        return .{ .blob_fn = Storage.Blob.get, .commands = &Storage.list };
    }

    pub fn withoutMonitorInMenu(self: SlashRegistry) SlashRegistry {
        var copy = self;
        copy.hide_monitor = true;
        return copy;
    }

    /// Commands omitted from discovery (`/help`, slash menu, completion) while
    /// still remaining routable when typed directly (such as `/monitor` when
    /// `experimental.monitor` is off, which prints the enable hint).
    pub fn hidesFromMenu(self: SlashRegistry, spec: PackedSlashSpec) bool {
        return self.hide_monitor and spec.kind == .monitor;
    }

    pub noinline fn commandText(self: SlashRegistry, spec: PackedSlashSpec) []const u8 {
        return spec.command.slice(self.blob_fn());
    }

    pub noinline fn aliasesBytes(self: SlashRegistry, spec: PackedSlashSpec) []const u8 {
        return spec.aliases.slice(self.blob_fn());
    }

    pub noinline fn helpEntry(self: SlashRegistry, spec: PackedSlashSpec) ?[]const u8 {
        return spec.help_entry.optional(self.blob_fn());
    }

    pub noinline fn completionDescription(self: SlashRegistry, spec: PackedSlashSpec) ?[]const u8 {
        return spec.completion_description.optional(self.blob_fn());
    }

    pub fn lookup(self: SlashRegistry, command: []const u8) ?*const PackedSlashSpec {
        const matched = self.matchExact(command) orelse return null;
        return matched.command;
    }

    pub fn matchExact(self: SlashRegistry, command: []const u8) ?Match {
        for (self.commands) |*entry| {
            const primary = self.commandText(entry.*);
            if (matchesSlashToken(command, primary)) return .{ .command = entry, .token = primary };
            var aliases: PackedWordIter = .{ .bytes = self.aliasesBytes(entry.*) };
            while (aliases.next()) |alias| {
                if (matchesSlashToken(command, alias)) return .{ .command = entry, .token = alias };
            }
        }
        return null;
    }

    pub fn matchEntryPrefix(self: SlashRegistry, command: []const u8, entry: *const PackedSlashSpec) ?[]const u8 {
        for (self.commands) |*candidate| {
            if (candidate != entry) continue;
            const primary = self.commandText(candidate.*);
            if (startsWithSlashPrefix(command, primary)) return primary;
            var aliases: PackedWordIter = .{ .bytes = self.aliasesBytes(candidate.*) };
            while (aliases.next()) |alias| {
                if (startsWithSlashPrefix(command, alias)) return alias;
            }
            return null;
        }
        return null;
    }

    fn matchesSlashToken(input: []const u8, command: []const u8) bool {
        if (std.mem.eql(u8, input, command)) return true;
        if (input.len == 0) return false;
        const last = input[input.len - 1];
        if (last != ' ' and last != '\t') return false;
        const trimmed = std.mem.trimEnd(u8, input, " \t");
        return std.mem.eql(u8, trimmed, command);
    }

    fn startsWithSlashPrefix(input: []const u8, command: []const u8) bool {
        if (!std.mem.startsWith(u8, input, command)) return false;
        return input.len == command.len or input[command.len] == ' ' or input[command.len] == '\t';
    }
};

const child_chat_slash_command_count: usize = 3;

fn childChatSlashRegistry(
    registry: SlashRegistry,
    storage: *[child_chat_slash_command_count]PackedSlashSpec,
) SlashRegistry {
    var count: usize = 0;
    for (registry.commands) |spec| {
        switch (spec.kind) {
            .quit, .model, .skills => {
                std.debug.assert(count < storage.len);
                storage[count] = spec;
                count += 1;
            },
            else => {},
        }
    }
    return .{ .blob_fn = registry.blob_fn, .commands = storage[0..count] };
}

pub const HelpMenu = struct {
    active: bool = false,
    category: ?SlashPresentationCategory = null,
    selected_index: usize = 0,
    window_start: usize = 0,

    pub fn open(self: *HelpMenu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *HelpMenu) void {
        self.* = .{};
    }

    pub fn resetForQuery(self: *HelpMenu) void {
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn cycleCategory(self: *HelpMenu, delta: i32) bool {
        if (!self.active or delta == 0) return false;
        const count: i32 = @intCast(@typeInfo(SlashPresentationCategory).@"enum".field_names.len + 1);
        var next: i32 = if (self.category) |category|
            @as(i32, @intCast(@backingInt(category))) + 1
        else
            0;
        next += delta;
        while (next < 0) next += count;
        while (next >= count) next -= count;
        self.category = if (next == 0)
            null
        else
            @fromBackingInt(@intCast(next - 1));
        self.resetForQuery();
        return true;
    }

    pub fn move(self: *HelpMenu, registry: SlashRegistry, query: []const u8, delta: i32, visible_items: u16) bool {
        const item_count = helpCatalogCountForCategory(registry, self.category, query);
        if (!self.active or item_count == 0) return false;
        list_window.advanceSelectionWithin(&self.selected_index, &self.window_start, item_count, delta, @max(visible_items, 1));
        return true;
    }

    pub fn selectedSpec(self: *const HelpMenu, registry: SlashRegistry, query: []const u8) ?*const PackedSlashSpec {
        const item_count = helpCatalogCountForCategory(registry, self.category, query);
        if (!self.active or item_count == 0) return null;
        return helpCatalogSpecAtForCategory(registry, self.category, query, self.selected_index % item_count);
    }
};

pub const top_level_help_default_width: usize = 80;

pub const HelpStyle = enum {
    plain,
    ansi,
};

const HelpRole = enum {
    brand,
    heading,
    syntax,
    muted,
    label,
    link,
};

/// False when `registry` leaves `kind` out, such as an experimental command in a stable build.
pub fn matchesTopLevel(registry: TopLevelRegistry, token: []const u8, kind: TopLevelKind) bool {
    for (registry.specs) |spec| {
        if (spec.kind == kind) return matchesPackedCommandToken(token, spec.token.slice(registry.blob), spec.aliases.slice(registry.blob));
    }
    return false;
}

pub fn matchesSlashExact(registry: SlashRegistry, cmd: []const u8, kind: SlashKind) bool {
    const matched = registry.matchExact(cmd) orelse return false;
    return matched.command.kind == kind;
}

pub fn matchedSlashPrefix(registry: SlashRegistry, cmd: []const u8, kind: SlashKind) ?[]const u8 {
    return registry.matchEntryPrefix(cmd, slashSpecPtr(registry, kind));
}

pub fn renderTopLevelHelp(alloc: Allocator, registry: TopLevelRegistry, columns: usize, version: []const u8) ![]u8 {
    return renderTopLevelHelpWithStyle(alloc, registry, columns, version, .plain);
}

pub fn renderTopLevelHelpWithStyle(alloc: Allocator, registry: TopLevelRegistry, columns: usize, version: []const u8, style: HelpStyle) ![]u8 {
    const width = normalizedTopLevelHelpWidth(columns);
    const command_usage_width = maxTopLevelHelpUsageWidth(registry);
    const flag_usage_width = maxTopLevelFlagUsageWidth(registry);
    const resource_label_width = maxTopLevelResourceLabelWidth(registry);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeStyled(&out.writer, style, .brand, "𝒇x");
    try out.writer.writeByte(' ');
    try writeStyleStart(&out.writer, style, .muted);
    try out.writer.writeByte('v');
    try out.writer.writeAll(version);
    try writeStyleEnd(&out.writer, style);
    try out.writer.writeByte('\n');
    const help_blob = registry.helpBlob();
    try writeWrappedStyledLine(&out.writer, "", "", registry.description.slice(help_blob), width, style, .muted);
    try out.writer.writeByte('\n');
    try writeWrappedStyledLine(&out.writer, "", "", registry.interactive_hint.slice(help_blob), width, style, .muted);

    try writeSectionHeading(&out.writer, style, "Usage:");
    try writeWrappedStyledLine(&out.writer, "  ", "  ", "fx [flags]", width, style, .syntax);
    try writeWrappedStyledLine(&out.writer, "  ", "  ", "fx [flags] \"<prompt>\"", width, style, .syntax);
    try writeWrappedStyledLine(&out.writer, "  ", "  ", "fx <command> [...flags] [...args]", width, style, .syntax);

    try writeSectionHeading(&out.writer, style, "Commands:");
    for (registry.help_groups, 0..) |group, group_index| {
        if (group_index > 0) try out.writer.writeByte('\n');
        for (registry.helpGroupEntries(group)) |entry| {
            try writeTopLevelHelpEntry(&out.writer, registry, entry, command_usage_width, width, style);
        }
    }

    try writeSectionHeading(&out.writer, style, "Flags:");
    for (registry.flags) |flag| {
        try writeTopLevelFlag(&out.writer, help_blob, flag, flag_usage_width, width, style);
    }
    try out.writer.writeByte('\n');

    try writeStyled(&out.writer, style, .heading, "Examples:");
    try out.writer.writeByte('\n');
    for (registry.examples) |example| {
        try writeTopLevelExample(&out.writer, help_blob, example, width, style);
    }

    var notes_iter: PackedLineIter = .{ .bytes = registry.notes.slice(help_blob) };
    while (notes_iter.next()) |note| {
        try writeWrappedStyledLine(&out.writer, "", "", note, width, style, .muted);
    }

    try out.writer.writeByte('\n');
    for (registry.resources) |resource| {
        try writeTopLevelResource(&out.writer, help_blob, resource, resource_label_width, width, style);
    }

    return try out.toOwnedSlice();
}

pub fn renderTopLevelCommandHelp(alloc: Allocator, registry: TopLevelRegistry, kind: TopLevelKind) ![]u8 {
    const spec = topLevelSpec(registry, kind);
    const help_blob = registry.helpBlob();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("fx ");
    try out.writer.writeAll(spec.help_title.optional(help_blob) orelse spec.token.slice(registry.blob));
    try out.writer.writeAll("\n\n");
    try out.writer.writeAll(spec.summary.slice(help_blob));
    try out.writer.writeAll("\n\nUsage:\n");
    try out.writer.writeAll("  fx ");
    try out.writer.writeAll(spec.usage.slice(help_blob));
    try out.writer.writeByte('\n');

    const subs = registry.specSubcommands(spec);
    if (subs.len > 0) {
        try out.writer.writeAll("\nCommands:\n");
        try writeSubcommandRows(&out.writer, registry, subs, "", subcommandUsageWidth(registry, subs, 0));
    }

    const opts = registry.specOptions(spec);
    if (opts.len() > 0) {
        var flag_width: usize = 0;
        for (0..opts.len()) |i| {
            if (opts.replacement(i) == null and !opts.hidden(i)) flag_width = @max(flag_width, opts.flag(i).len);
        }

        try out.writer.writeAll("\nOptions:\n");
        for (0..opts.len()) |i| {
            if (opts.replacement(i) != null or opts.hidden(i)) continue;
            const flag = opts.flag(i);
            try out.writer.writeAll("  ");
            try out.writer.writeAll(flag);
            try writePadding(&out.writer, flag_width - flag.len + 2);
            try out.writer.writeAll(opts.description(i));
            try out.writer.writeByte('\n');
        }
    }

    const details_bytes = spec.details.slice(help_blob);
    if (details_bytes.len > 0) {
        try out.writer.writeByte('\n');
        var lines: PackedLineIter = .{ .bytes = details_bytes };
        while (lines.next()) |line| {
            try out.writer.writeAll(line);
            try out.writer.writeByte('\n');
        }
    }

    return try out.toOwnedSlice();
}

/// The widest `prefix usage` among the rows `writeSubcommandRows` prints.
fn subcommandUsageWidth(registry: TopLevelRegistry, subcommands: []const PackedSubcommand, prefix_len: usize) usize {
    const help_blob = registry.helpBlob();
    var width: usize = 0;
    for (subcommands) |sub| {
        const usage = sub.usage.slice(help_blob);
        if (sub.description.len > 0) width = @max(width, prefix_len + usage.len);
        width = @max(width, subcommandUsageWidth(registry, registry.subcommandChildren(sub), prefix_len + sub.name(help_blob).len + 1));
    }
    return width;
}

/// One row per word that has a description, then its own words prefixed
/// with it, so `trust` lists `trust approve NAME`.
fn writeSubcommandRows(writer: *std.Io.Writer, registry: TopLevelRegistry, subcommands: []const PackedSubcommand, prefix: []const u8, width: usize) std.Io.Writer.Error!void {
    const help_blob = registry.helpBlob();
    for (subcommands) |sub| {
        const usage = sub.usage.slice(help_blob);
        if (sub.description.len > 0) {
            try writer.writeAll("  ");
            try writer.writeAll(prefix);
            try writer.writeAll(usage);
            try writePadding(writer, width - prefix.len - usage.len + 2);
            try writer.writeAll(sub.description.slice(help_blob));
            try writer.writeByte('\n');
        }
        const children = registry.subcommandChildren(sub);
        if (children.len > 0) {
            var buffer: [128]u8 = undefined;
            const nested = std.mem.print(&buffer, "{s}{s} ", .{ prefix, sub.name(help_blob) }) catch prefix;
            try writeSubcommandRows(writer, registry, children, nested, width);
        }
    }
}

pub fn topLevelKindFromToken(registry: TopLevelRegistry, token: []const u8) ?TopLevelKind {
    for (registry.specs) |spec| {
        if (matchesPackedCommandToken(token, spec.token.slice(registry.blob), spec.aliases.slice(registry.blob))) return spec.kind;
    }
    return null;
}

pub fn renderSlashHelp(alloc: Allocator, registry: SlashRegistry) ![]u8 {
    return renderSlashEntries(alloc, registry, false);
}

fn renderSlashWelcome(alloc: Allocator, registry: SlashRegistry) ![]u8 {
    return renderSlashEntries(alloc, registry, true);
}

fn helpCatalogCount(registry: SlashRegistry, query: []const u8) usize {
    return helpCatalogCountForCategory(registry, null, query);
}

pub fn helpCatalogCountForCategory(
    registry: SlashRegistry,
    category: ?SlashPresentationCategory,
    query: []const u8,
) usize {
    return helpCatalogFilter(registry, category, query).count();
}

fn helpCatalogCategoryCount(registry: SlashRegistry, query: []const u8, category: SlashPresentationCategory) usize {
    return helpCatalogCountForCategory(registry, category, query);
}

fn helpCatalogSpecAt(registry: SlashRegistry, query: []const u8, display_index: usize) ?*const PackedSlashSpec {
    return helpCatalogSpecAtForCategory(registry, null, query, display_index);
}

pub fn helpCatalogSpecAtForCategory(
    registry: SlashRegistry,
    category: ?SlashPresentationCategory,
    query: []const u8,
    display_index: usize,
) ?*const PackedSlashSpec {
    const position = helpCatalogFilter(registry, category, query).at(display_index) orelse return null;
    return &registry.commands[position % registry.commands.len];
}

const help_categories = std.meta.tags(SlashPresentationCategory);

/// The `/help` menu in its order, category and then registry order, kept by
/// `fuzzy_match.Filter`. Base position `c * commands.len + i` holds command
/// `i` only when it is in the `c`th category, and only that category's
/// commands when the menu shows one.
const HelpCatalogMatches = struct {
    registry: SlashRegistry,
    category: ?SlashPresentationCategory,
    query: []const u8,

    pub fn matchAt(self: HelpCatalogMatches, position: usize) ?fuzzy_match.Match {
        const spec = self.registry.commands[position % self.registry.commands.len];
        if (self.registry.hidesFromMenu(spec)) return null;
        const category = help_categories[position / self.registry.commands.len];
        if (spec.presentation_category != category) return null;
        if (self.category) |shown| {
            if (shown != category) return null;
        }
        return helpCatalogSpecMatch(self.registry, spec, self.query);
    }
};

fn helpCatalogFilter(registry: SlashRegistry, category: ?SlashPresentationCategory, query: []const u8) fuzzy_match.Filter(HelpCatalogMatches) {
    return .init(.{ .registry = registry, .category = category, .query = query }, registry.commands.len * help_categories.len);
}

/// The `/help` menu matches a command by its name and every alias, and by
/// the words of its help entry, description, and category.
fn helpCatalogSpecMatch(registry: SlashRegistry, spec: PackedSlashSpec, query: []const u8) ?fuzzy_match.Match {
    const help_entry = registry.helpEntry(spec) orelse return null;
    const description = registry.completionDescription(spec) orelse return null;
    const category = spec.presentation_category orelse return null;

    var fields: [help_field_limit]fuzzy_match.Field = undefined;
    fields[0] = .{ .text = registry.commandText(spec) };
    var alias_count: usize = 0;
    var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
    while (aliases.next()) |alias| {
        if (alias_count >= help_field_limit - 4) break;
        fields[1 + alias_count] = .{ .text = alias };
        alias_count += 1;
    }
    const text_start = 1 + alias_count;
    fields[text_start] = .{ .text = help_entry, .kind = .text };
    fields[text_start + 1] = .{ .text = description, .kind = .text };
    fields[text_start + 2] = .{ .text = category.label(), .kind = .text };
    return fuzzy_match.match(query, fields[0 .. text_start + 3]);
}

/// Commands keep their aliases short; a command past this many has
/// its extra aliases ignored when matching.
const help_field_limit = 16;

pub fn topLevelUsage(registry: TopLevelRegistry, kind: TopLevelKind) []const u8 {
    return topLevelSpec(registry, kind).usage.slice(registry.helpBlob());
}

pub fn firstSlashCompletion(registry: SlashRegistry, prefix: []const u8) ?[]const u8 {
    if (prefix.len == 0 or prefix[0] != '/') return null;
    for (registry.commands) |spec| {
        if (registry.hidesFromMenu(spec)) continue;
        if (spec.help_entry.isNull()) continue;
        const command = registry.commandText(spec);
        if (std.mem.startsWith(u8, command, prefix) and command.len > prefix.len) {
            return command;
        }
        if (spec.show_aliases_in_completion) {
            var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
            while (aliases.next()) |alias| {
                if (std.mem.startsWith(u8, alias, prefix) and alias.len > prefix.len) {
                    return alias;
                }
            }
        }
    }
    return null;
}

const SlashCompletionMatch = struct {
    spec: *const PackedSlashSpec,
    command: []const u8,
};

/// A ranked listing orders by field only below `ranked_field_limit`, so the
/// `/` menu matches a command and at most that many less one of the aliases
/// shown in completion.
const completion_field_limit = fuzzy_match.ranked_field_limit;

/// The names the `/` menu matches a command by: the command, then the
/// aliases it shows in completion. The matched one is the one shown.
fn completionFields(registry: SlashRegistry, spec: PackedSlashSpec, buf: *[completion_field_limit]fuzzy_match.Field) []const fuzzy_match.Field {
    buf[0] = .{ .text = registry.commandText(spec) };
    if (!spec.show_aliases_in_completion) return buf[0..1];
    var alias_count: usize = 0;
    var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
    while (aliases.next()) |alias| {
        if (alias_count >= completion_field_limit - 1) break;
        buf[1 + alias_count] = .{ .text = alias };
        alias_count += 1;
    }
    return buf[0 .. 1 + alias_count];
}

/// The `/` menu's commands in registry order, for `fuzzy_match.Ranking`.
/// The prefix keeps its `/`, which matches every command's leading `/` and
/// is ignored between words.
const SlashCommandMatches = struct {
    registry: SlashRegistry,
    prefix: []const u8,

    pub fn matchAt(self: SlashCommandMatches, position: usize) ?fuzzy_match.Match {
        const spec = self.registry.commands[position];
        if (self.registry.hidesFromMenu(spec)) return null;
        if (spec.help_entry.isNull()) return null;
        var buf: [completion_field_limit]fuzzy_match.Field = undefined;
        return fuzzy_match.match(self.prefix, completionFields(self.registry, spec, &buf));
    }
};

fn slashCommandRanking(registry: SlashRegistry, prefix: []const u8) fuzzy_match.Ranking(SlashCommandMatches) {
    return .{ .context = .{ .registry = registry, .prefix = prefix }, .len = registry.commands.len };
}

/// The command or alias the `/` menu shows for `spec`, or null when it
/// does not match.
fn matchedCompletionCommand(registry: SlashRegistry, spec: PackedSlashSpec, prefix: []const u8) ?[]const u8 {
    var buf: [completion_field_limit]fuzzy_match.Field = undefined;
    const fields = completionFields(registry, spec, &buf);
    const found = fuzzy_match.match(prefix, fields) orelse return null;
    return fields[found.field].text;
}

fn nthSlashCommandCompletionMatch(registry: SlashRegistry, prefix: []const u8, n: usize) ?SlashCompletionMatch {
    const position = slashCommandRanking(registry, prefix).at(n) orelse return null;
    const spec = &registry.commands[position];
    return .{ .spec = spec, .command = matchedCompletionCommand(registry, spec.*, prefix) orelse return null };
}

pub fn slashCompletionPrefix(registry: SlashRegistry, input: []const u8) ?[]const u8 {
    const prefix = std.mem.trimStart(u8, input, " \t\r\n");
    if (prefix.len == 0 or prefix[0] != '/') return null;

    const command_end = std.mem.findAny(u8, prefix, " \t\r\n") orelse return prefix;
    const spec = registry.lookup(prefix[0..command_end]) orelse return prefix;
    if (!spec.has_args) return null;
    return prefix;
}

/// What Enter sends for `text` while the `/` menu shows completions: the
/// `selected_index`th completion, or `text` itself when none matches. Words
/// after a command that `text` names exactly are that command's own, so a
/// completion that names a command alone never replaces them: `/rename
/// name` stays a title even though every word of it matches `/rename`.
/// Borrows `text` or the registry.
pub fn resolveSlashSubmission(registry: SlashRegistry, text: []const u8, selected_index: usize) []const u8 {
    const count = slashCompletionCount(registry, text);
    if (count == 0) return text;
    const completion = nthSlashCompletion(registry, text, selected_index % count) orelse return text;
    if (keepsTypedArguments(registry, text, completion)) return text;
    return completion;
}

/// Whether `completion`, which names a command alone, would drop the words
/// typed after the command that `text` names exactly. Enter and Tab keep
/// them then.
pub fn keepsTypedArguments(registry: SlashRegistry, text: []const u8, completion: []const u8) bool {
    return namesCommandWithArguments(registry, text) and std.mem.findAny(u8, completion, " \t") == null;
}

fn namesCommandWithArguments(registry: SlashRegistry, text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const command_end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse return false;
    if (registry.lookup(trimmed[0..command_end]) == null) return false;
    return std.mem.trim(u8, trimmed[command_end..], " \t\r\n").len > 0;
}

pub fn slashCompletionCount(registry: SlashRegistry, prefix: []const u8) usize {
    if (runtimeArgQuery(registry, prefix)) |query| {
        return runtimeArgFilter(query).count();
    }
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return allowlistArgCompletionCount(query);
    }
    if (statuslineArgCompletionPrefix(prefix)) |query| {
        return statuslineArgCompletionCount(query);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return notificationsArgCompletionCount(query);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return permissionsArgCompletionCount(query);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return workspaceArgCompletionCount(query);
    }
    if (prefix.len == 0 or prefix[0] != '/') return 0;
    return slashCommandRanking(registry, prefix).count();
}

pub fn nthSlashCompletion(registry: SlashRegistry, prefix: []const u8, n: usize) ?[]const u8 {
    if (runtimeArgQuery(registry, prefix)) |query| {
        return (nthRuntimeArg(query, n) orelse return null).full;
    }
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return nthAllowlistArgCompletion(query, n);
    }
    if (statuslineArgCompletionPrefix(prefix)) |query| {
        return nthStatuslineArgCompletion(query, n);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return nthNotificationsArgCompletion(query, n);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return nthPermissionsArgCompletion(query, n);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return nthWorkspaceArgCompletion(query, n);
    }
    if (prefix.len == 0 or prefix[0] != '/') return null;
    return (nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null).command;
}

/// Returns the byte offset where the argument portion begins for
/// known arg-completion commands. Returns 0 when
/// the prefix is not an arg-completion command.
pub fn argCompletionAnchor(prefix: []const u8) usize {
    if (mcpVerbsOn() and argCompletionPrefix(prefix, "/mcp") != null) return "/mcp ".len;
    if (argCompletionPrefix(prefix, "/launch") != null) return "/launch ".len;
    if (statuslineArgCompletionPrefix(prefix) != null) return "/statusline ".len;
    if (notificationsArgCompletionPrefix(prefix) != null) return "/sound ".len;
    if (themeArgCompletionPrefix(prefix) != null) return "/theme ".len;
    if (permissionsArgCompletionPrefix(prefix) != null) return "/permissions ".len;
    if (workspaceArgCompletionPrefix(prefix) != null) return "/workspace ".len;
    if (allowlistArgCompletionAnchor(prefix)) |anchor| return anchor;
    return 0;
}

/// Like `nthSlashCompletion` but returns the display label only.
/// For argument completions the command prefix is stripped so the bar
/// shows only the argument. For everything else the
/// full command string is returned unchanged.
pub fn nthSlashCompletionLabel(registry: SlashRegistry, prefix: []const u8, n: usize) ?[]const u8 {
    if (runtimeArgQuery(registry, prefix)) |query| {
        const entry = nthRuntimeArg(query, n) orelse return null;
        return entry.full[runtimeArgCommand(query.group).len + 1 ..];
    }
    if (allowlistArgCompletionPrefix(prefix)) |query| {
        return nthAllowlistArgLabel(query, n);
    }
    if (statuslineArgCompletionPrefix(prefix)) |query| {
        return nthStatuslineArgLabel(query, n);
    }
    if (notificationsArgCompletionPrefix(prefix)) |query| {
        return nthNotificationsArgLabel(query, n);
    }
    if (permissionsArgCompletionPrefix(prefix)) |query| {
        return nthPermissionsArgLabel(query, n);
    }
    if (workspaceArgCompletionPrefix(prefix)) |query| {
        return nthWorkspaceArgLabel(query, n);
    }
    return nthSlashCompletion(registry, prefix, n);
}

/// Whether completion `n`, selected, draws its description selected too.
pub fn nthSlashCompletionSelectsDescription(registry: SlashRegistry, prefix: []const u8, n: usize) bool {
    const query = runtimeArgQuery(registry, prefix) orelse return false;
    return (nthRuntimeArg(query, n) orelse return false).select_description;
}

pub fn nthSlashCompletionDescription(registry: SlashRegistry, prefix: []const u8, n: usize) ?[]const u8 {
    if (runtimeArgQuery(registry, prefix)) |query| {
        return (nthRuntimeArg(query, n) orelse return null).description;
    }
    if (allowlistArgCompletionPrefix(prefix) != null) return null;
    if (statuslineArgCompletionPrefix(prefix) != null) return null;
    if (notificationsArgCompletionPrefix(prefix) != null) return null;
    if (permissionsArgCompletionPrefix(prefix) != null) return null;
    if (workspaceArgCompletionPrefix(prefix) != null) return null;
    if (prefix.len == 0 or prefix[0] != '/') return null;
    const matched = nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null;
    return registry.completionDescription(matched.spec.*);
}

pub fn nthSlashCompletionCategory(registry: SlashRegistry, prefix: []const u8, n: usize) ?SlashPresentationCategory {
    if (argCompletionAnchor(prefix) != 0) return null;
    if (prefix.len == 0 or prefix[0] != '/') return null;
    return (nthSlashCommandCompletionMatch(registry, prefix, n) orelse return null).spec.presentation_category;
}

pub fn slashCompletionHasArgs(registry: SlashRegistry, command: []const u8) bool {
    if (allowlistCompletionHasArgs(command)) return true;
    if (std.mem.eql(u8, command, "/workspace add") or
        std.mem.eql(u8, command, "/workspace remove")) return true;
    for (registry.commands) |spec| {
        if (registry.hidesFromMenu(spec)) continue;
        if (std.mem.eql(u8, registry.commandText(spec), command)) return spec.has_args;
        var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
        while (aliases.next()) |alias| {
            if (std.mem.eql(u8, alias, command)) return spec.has_args;
        }
    }
    return false;
}

fn allowlistCompletionHasArgs(command: []const u8) bool {
    const completions_with_more_args = packWords(.{
        "/allowlist add",
        "/allowlist remove",
        "/allowlist reset",
        "/allowlist view",
        "/allowlist workspace",
        "/allowlist global",
        "/allowlist workspace add",
        "/allowlist workspace remove",
        "/allowlist workspace reset",
        "/allowlist global add",
        "/allowlist global remove",
        "/allowlist global reset",
        "/allowlist add command",
        "/allowlist add tool",
        "/allowlist add url",
        "/allowlist add web-fetch-domain",
        "/allowlist remove command",
        "/allowlist remove tool",
        "/allowlist remove url",
        "/allowlist remove web-fetch-domain",
        "/allowlist workspace add command",
        "/allowlist workspace add tool",
        "/allowlist workspace add url",
        "/allowlist workspace add web-fetch-domain",
        "/allowlist workspace remove command",
        "/allowlist workspace remove tool",
        "/allowlist workspace remove url",
        "/allowlist workspace remove web-fetch-domain",
        "/allowlist global add command",
        "/allowlist global add tool",
        "/allowlist global add url",
        "/allowlist global add web-fetch-domain",
        "/allowlist global remove command",
        "/allowlist global remove tool",
        "/allowlist global remove url",
        "/allowlist global remove web-fetch-domain",
    });
    var iter: PackedWordIter = .{ .bytes = &completions_with_more_args };
    while (iter.next()) |completion| {
        if (std.mem.eql(u8, command, completion)) return true;
    }
    return false;
}

const statusline_arg_completions = packWords(.{
    "/statusline context",
    "/statusline session",
    "/statusline workspace",
});

const notifications_arg_completions = packWords(.{
    "/sound on",
    "/sound off",
    "/sound max",
});

const permissions_arg_completions = packWords(.{
    "/permissions ask",
    "/permissions auto",
    "/permissions remember",
    "/permissions revoke",
    "/permissions full-access",
    "/permissions reset",
});

const workspace_arg_completions = packWords(.{
    "/workspace list",
    "/workspace add",
    "/workspace remove",
    "/workspace clear",
});

const allowlist_action_completions = packWords(.{
    "/allowlist view",
    "/allowlist add",
    "/allowlist remove",
    "/allowlist reset",
    "/allowlist workspace",
    "/allowlist global",
});

const allowlist_view_completions = packWords(.{
    "/allowlist view effective",
    "/allowlist view workspace",
    "/allowlist view global",
});

const allowlist_scoped_action_suffixes = [_][]const u8{
    "add",
    "remove",
    "reset",
};

const allowlist_add_kind_source = [_][]const u8{
    "/allowlist add command",
    "/allowlist add tool",
    "/allowlist add url",
    "/allowlist add web-fetch-domain",
};
const allowlist_add_kind_completions = packWords(allowlist_add_kind_source);

const allowlist_remove_kind_source = [_][]const u8{
    "/allowlist remove command",
    "/allowlist remove tool",
    "/allowlist remove url",
    "/allowlist remove web-fetch-domain",
};
const allowlist_remove_kind_completions = packWords(allowlist_remove_kind_source);

const allowlist_reset_scope_source = [_][]const u8{
    "/allowlist reset commands",
    "/allowlist reset tools",
    "/allowlist reset urls",
    "/allowlist reset web-fetch-domains",
    "/allowlist reset all",
};
const allowlist_reset_scope_completions = packWords(allowlist_reset_scope_source);

const allowlist_add_tool_source = [_][]const u8{
    "/allowlist add tool read_file",
    "/allowlist add tool write_file",
    "/allowlist add tool edit_file",
    "/allowlist add tool glob_files",
    "/allowlist add tool grep_files",
    "/allowlist add tool skill",
    "/allowlist add tool install_skill",
    "/allowlist add tool subagent",
};
const allowlist_add_tool_completions = packWords(allowlist_add_tool_source);

const allowlist_remove_tool_source = [_][]const u8{
    "/allowlist remove tool read_file",
    "/allowlist remove tool write_file",
    "/allowlist remove tool edit_file",
    "/allowlist remove tool glob_files",
    "/allowlist remove tool grep_files",
    "/allowlist remove tool skill",
    "/allowlist remove tool install_skill",
    "/allowlist remove tool subagent",
};
const allowlist_remove_tool_completions = packWords(allowlist_remove_tool_source);

fn scopedAllowlistCompletions(
    comptime scope: []const u8,
    comptime source: anytype,
) [source.len][]const u8 {
    var result: [source.len][]const u8 = undefined;
    inline for (source, 0..) |completion, idx| {
        const suffix = if (std.mem.startsWith(u8, completion, "/allowlist "))
            completion["/allowlist ".len..]
        else
            completion;
        result[idx] = std.fmt.comptimePrint("/allowlist {s} {s}", .{ scope, suffix });
    }
    return result;
}

const allowlist_workspace_action_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_scoped_action_suffixes));
const allowlist_global_action_completions = packWords(scopedAllowlistCompletions("global", allowlist_scoped_action_suffixes));
const allowlist_workspace_add_kind_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_add_kind_source));
const allowlist_global_add_kind_completions = packWords(scopedAllowlistCompletions("global", allowlist_add_kind_source));
const allowlist_workspace_remove_kind_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_remove_kind_source));
const allowlist_global_remove_kind_completions = packWords(scopedAllowlistCompletions("global", allowlist_remove_kind_source));
const allowlist_workspace_reset_scope_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_reset_scope_source));
const allowlist_global_reset_scope_completions = packWords(scopedAllowlistCompletions("global", allowlist_reset_scope_source));
const allowlist_workspace_add_tool_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_add_tool_source));
const allowlist_global_add_tool_completions = packWords(scopedAllowlistCompletions("global", allowlist_add_tool_source));
const allowlist_workspace_remove_tool_completions = packWords(scopedAllowlistCompletions("workspace", allowlist_remove_tool_source));
const allowlist_global_remove_tool_completions = packWords(scopedAllowlistCompletions("global", allowlist_remove_tool_source));

/// `/mcp` completes the MCP verbs and server names.
fn mcpVerbsOn() bool {
    return true;
}

/// The command a non-empty group of the app's completions is for.
fn runtimeArgCommand(group: []const ArgumentCompletion) []const u8 {
    const first = group[0].full;
    return first[0 .. std.mem.findScalar(u8, first, ' ') orelse first.len];
}

/// The app's completions for the command `prefix` starts with, and what
/// follows that command, untrimmed at the end so a finished word moves on
/// to the next one.
const RuntimeArgQuery = struct {
    group: []const ArgumentCompletion,
    text: []const u8,
};

fn runtimeArgQuery(registry: SlashRegistry, prefix: []const u8) ?RuntimeArgQuery {
    for (registry.argument_groups) |group| {
        if (group.len == 0) continue;
        const command = runtimeArgCommand(group);
        if (!std.mem.startsWith(u8, prefix, command) or prefix.len == command.len) continue;
        if (prefix[command.len] != ' ') continue;
        return .{ .group = group, .text = std.mem.trimStart(u8, prefix[command.len..], " ") };
    }
    return null;
}

/// Before the first space a verb matches by prefix. After it the verb must
/// be complete, and the name matches as every menu matches. The list keeps
/// its order (`fuzzy_match.Filter`).
const RuntimeArgMatches = struct {
    group: []const ArgumentCompletion,
    query: []const u8,

    pub fn matchAt(self: RuntimeArgMatches, position: usize) ?fuzzy_match.Match {
        const command = runtimeArgCommand(self.group);
        const rest = self.group[position].full[command.len + 1 ..];
        const query_space = std.mem.findScalar(u8, self.query, ' ');
        const rest_space = std.mem.findScalar(u8, rest, ' ');
        if ((query_space == null) != (rest_space == null)) return null;
        const verb_end = rest_space orelse
            return if (std.ascii.startsWithIgnoreCase(rest, self.query)) .{ .tier = .prefix, .field = 0 } else null;
        if (!std.ascii.eqlIgnoreCase(rest[0..verb_end], self.query[0..query_space.?])) return null;
        const arg_query = self.query[query_space.? + 1 ..];
        if (std.mem.eql(u8, command, "/mcp") and hasOptionToken(arg_query)) return null;
        return fuzzy_match.match(arg_query, &.{.{ .text = rest[verb_end + 1 ..] }});
    }
};

fn hasOptionToken(text: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (tokens.next()) |token| {
        const first = std.mem.trimStart(u8, token, "'\"\\");
        if (first.len > 0 and first[0] == '-') return true;
    }
    return false;
}

fn runtimeArgFilter(query: RuntimeArgQuery) fuzzy_match.Filter(RuntimeArgMatches) {
    return .init(.{ .group = query.group, .query = query.text }, query.group.len);
}

fn nthRuntimeArg(query: RuntimeArgQuery, n: usize) ?ArgumentCompletion {
    return query.group[runtimeArgFilter(query).at(n) orelse return null];
}

fn argCompletionPrefix(prefix: []const u8, command: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, prefix, command)) return null;
    if (prefix.len == command.len) return null;
    const boundary = prefix[command.len];
    if (boundary != ' ' and boundary != '\t') return null;
    return std.mem.trim(u8, prefix[command.len..], " \t");
}

fn rawArgCompletionPrefix(prefix: []const u8, command: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, prefix, command)) return null;
    if (prefix.len == command.len) return null;
    const boundary = prefix[command.len];
    if (boundary != ' ' and boundary != '\t') return null;
    return std.mem.trimStart(u8, prefix[command.len..], " \t");
}

fn allowlistArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return rawArgCompletionPrefix(prefix, "/allowlist");
}

fn statuslineArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/statusline");
}

fn notificationsArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/sound");
}

pub fn themeArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/theme");
}

fn permissionsArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/permissions");
}

fn workspaceArgCompletionPrefix(prefix: []const u8) ?[]const u8 {
    return argCompletionPrefix(prefix, "/workspace");
}

fn argCompletionCount(completions: []const u8, command_with_space_len: usize, query: []const u8) usize {
    var count: usize = 0;
    var iter: PackedWordIter = .{ .bytes = completions };
    while (iter.next()) |completion| {
        if (argCompletionMatches(completion, command_with_space_len, query)) count += 1;
    }
    return count;
}

fn statuslineArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&statusline_arg_completions, "/statusline ".len, query);
}

fn notificationsArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&notifications_arg_completions, "/sound ".len, query);
}

fn permissionsArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&permissions_arg_completions, "/permissions ".len, query);
}

fn workspaceArgCompletionCount(query: []const u8) usize {
    return argCompletionCount(&workspace_arg_completions, "/workspace ".len, query);
}

fn allowlistArgCompletionCount(query: []const u8) usize {
    const state = allowlistArgCompletionState(query);
    return argCompletionCount(state.completions, state.label_offset, state.query);
}

fn nthArgCompletion(completions: []const u8, command_with_space_len: usize, query: []const u8, n: usize) ?[]const u8 {
    var idx: usize = 0;
    var iter: PackedWordIter = .{ .bytes = completions };
    while (iter.next()) |completion| {
        if (!argCompletionMatches(completion, command_with_space_len, query)) continue;
        if (idx == n) return completion;
        idx += 1;
    }
    return null;
}

fn nthStatuslineArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&statusline_arg_completions, "/statusline ".len, query, n);
}

fn nthStatuslineArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthStatuslineArgCompletion(query, n) orelse return null;
    return full["/statusline ".len..];
}

fn nthNotificationsArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&notifications_arg_completions, "/sound ".len, query, n);
}

fn nthNotificationsArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthNotificationsArgCompletion(query, n) orelse return null;
    return full["/sound ".len..];
}

fn nthPermissionsArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&permissions_arg_completions, "/permissions ".len, query, n);
}

fn nthPermissionsArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthPermissionsArgCompletion(query, n) orelse return null;
    return full["/permissions ".len..];
}

fn nthWorkspaceArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    return nthArgCompletion(&workspace_arg_completions, "/workspace ".len, query, n);
}

fn nthWorkspaceArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const full = nthWorkspaceArgCompletion(query, n) orelse return null;
    return full["/workspace ".len..];
}

fn nthAllowlistArgCompletion(query: []const u8, n: usize) ?[]const u8 {
    const state = allowlistArgCompletionState(query);
    return nthArgCompletion(state.completions, state.label_offset, state.query, n);
}

fn nthAllowlistArgLabel(query: []const u8, n: usize) ?[]const u8 {
    const state = allowlistArgCompletionState(query);
    const full = nthArgCompletion(state.completions, state.label_offset, state.query, n) orelse return null;
    return full[state.label_offset..];
}

fn argCompletionMatches(completion: []const u8, command_with_space_len: usize, query: []const u8) bool {
    const arg = completion[command_with_space_len..];
    return query.len == 0 or std.ascii.startsWithIgnoreCase(arg, query);
}

const AllowlistArgCompletionState = struct {
    completions: []const u8,
    label_offset: usize,
    query: []const u8,
};

fn allowlistArgCompletionState(query: []const u8) AllowlistArgCompletionState {
    const split = splitAllowlistArgQuery(query);
    if (split.has_rest) {
        if (std.ascii.eqlIgnoreCase(split.word, "view")) {
            return .{
                .completions = &allowlist_view_completions,
                .label_offset = "/allowlist view ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "workspace")) {
            return scopedAllowlistArgCompletionState(.workspace, split.rest);
        }
        if (std.ascii.eqlIgnoreCase(split.word, "global")) {
            return scopedAllowlistArgCompletionState(.global, split.rest);
        }
        if (std.ascii.eqlIgnoreCase(split.word, "add")) {
            if (allowlistToolArgQuery(split.rest)) |tool_query| {
                return .{
                    .completions = &allowlist_add_tool_completions,
                    .label_offset = "/allowlist add tool ".len,
                    .query = tool_query,
                };
            }
            return .{
                .completions = &allowlist_add_kind_completions,
                .label_offset = "/allowlist add ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
            if (allowlistToolArgQuery(split.rest)) |tool_query| {
                return .{
                    .completions = &allowlist_remove_tool_completions,
                    .label_offset = "/allowlist remove tool ".len,
                    .query = tool_query,
                };
            }
            return .{
                .completions = &allowlist_remove_kind_completions,
                .label_offset = "/allowlist remove ".len,
                .query = split.rest,
            };
        }
        if (std.ascii.eqlIgnoreCase(split.word, "reset")) {
            return .{
                .completions = &allowlist_reset_scope_completions,
                .label_offset = "/allowlist reset ".len,
                .query = split.rest,
            };
        }
        return .{ .completions = &.{}, .label_offset = "/allowlist ".len, .query = "" };
    }

    return .{
        .completions = &allowlist_action_completions,
        .label_offset = "/allowlist ".len,
        .query = split.word,
    };
}

const AllowlistCompletionScope = enum {
    workspace,
    global,
};

fn scopedAllowlistArgCompletionState(
    scope: AllowlistCompletionScope,
    query: []const u8,
) AllowlistArgCompletionState {
    const scope_label = @tagName(scope);
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) {
        return switch (scope) {
            .workspace => .{
                .completions = &allowlist_workspace_action_completions,
                .label_offset = "/allowlist workspace ".len,
                .query = split.word,
            },
            .global => .{
                .completions = &allowlist_global_action_completions,
                .label_offset = "/allowlist global ".len,
                .query = split.word,
            },
        };
    }

    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest)) |tool_query| {
            return switch (scope) {
                .workspace => .{
                    .completions = &allowlist_workspace_add_tool_completions,
                    .label_offset = "/allowlist workspace add tool ".len,
                    .query = tool_query,
                },
                .global => .{
                    .completions = &allowlist_global_add_tool_completions,
                    .label_offset = "/allowlist global add tool ".len,
                    .query = tool_query,
                },
            };
        }
        return switch (scope) {
            .workspace => .{
                .completions = &allowlist_workspace_add_kind_completions,
                .label_offset = "/allowlist workspace add ".len,
                .query = split.rest,
            },
            .global => .{
                .completions = &allowlist_global_add_kind_completions,
                .label_offset = "/allowlist global add ".len,
                .query = split.rest,
            },
        };
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest)) |tool_query| {
            return switch (scope) {
                .workspace => .{
                    .completions = &allowlist_workspace_remove_tool_completions,
                    .label_offset = "/allowlist workspace remove tool ".len,
                    .query = tool_query,
                },
                .global => .{
                    .completions = &allowlist_global_remove_tool_completions,
                    .label_offset = "/allowlist global remove tool ".len,
                    .query = tool_query,
                },
            };
        }
        return switch (scope) {
            .workspace => .{
                .completions = &allowlist_workspace_remove_kind_completions,
                .label_offset = "/allowlist workspace remove ".len,
                .query = split.rest,
            },
            .global => .{
                .completions = &allowlist_global_remove_kind_completions,
                .label_offset = "/allowlist global remove ".len,
                .query = split.rest,
            },
        };
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) {
        return switch (scope) {
            .workspace => .{
                .completions = &allowlist_workspace_reset_scope_completions,
                .label_offset = "/allowlist workspace reset ".len,
                .query = split.rest,
            },
            .global => .{
                .completions = &allowlist_global_reset_scope_completions,
                .label_offset = "/allowlist global reset ".len,
                .query = split.rest,
            },
        };
    }
    return .{
        .completions = &.{},
        .label_offset = "/allowlist ".len + scope_label.len + 1,
        .query = "",
    };
}

fn allowlistArgCompletionAnchor(prefix: []const u8) ?usize {
    const query = allowlistArgCompletionPrefix(prefix) orelse return null;
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) return "/allowlist ".len;
    if (std.ascii.eqlIgnoreCase(split.word, "view")) return "/allowlist view ".len;
    if (std.ascii.eqlIgnoreCase(split.word, "workspace")) {
        return scopedAllowlistArgCompletionAnchor(.workspace, split.rest);
    }
    if (std.ascii.eqlIgnoreCase(split.word, "global")) {
        return scopedAllowlistArgCompletionAnchor(.global, split.rest);
    }
    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest) != null) return "/allowlist add tool ".len;
        return "/allowlist add ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest) != null) return "/allowlist remove tool ".len;
        return "/allowlist remove ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) return "/allowlist reset ".len;
    return "/allowlist ".len;
}

fn scopedAllowlistArgCompletionAnchor(
    scope: AllowlistCompletionScope,
    query: []const u8,
) usize {
    const split = splitAllowlistArgQuery(query);
    const base = switch (scope) {
        .workspace => "/allowlist workspace ",
        .global => "/allowlist global ",
    };
    if (!split.has_rest) return base.len;
    if (std.ascii.eqlIgnoreCase(split.word, "add")) {
        if (allowlistToolArgQuery(split.rest) != null) return base.len + "add tool ".len;
        return base.len + "add ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "remove")) {
        if (allowlistToolArgQuery(split.rest) != null) return base.len + "remove tool ".len;
        return base.len + "remove ".len;
    }
    if (std.ascii.eqlIgnoreCase(split.word, "reset")) return base.len + "reset ".len;
    return base.len;
}

fn allowlistToolArgQuery(query: []const u8) ?[]const u8 {
    const split = splitAllowlistArgQuery(query);
    if (!split.has_rest) return null;
    if (!std.ascii.eqlIgnoreCase(split.word, "tool")) return null;
    return split.rest;
}

const AllowlistArgQuery = struct {
    word: []const u8,
    rest: []const u8,
    has_rest: bool,
};

fn splitAllowlistArgQuery(query: []const u8) AllowlistArgQuery {
    const trimmed_start = std.mem.trimStart(u8, query, " \t");
    for (trimmed_start, 0..) |c, idx| {
        if (c == ' ' or c == '\t') {
            return .{
                .word = trimmed_start[0..idx],
                .rest = std.mem.trimStart(u8, trimmed_start[idx + 1 ..], " \t"),
                .has_rest = true,
            };
        }
    }
    return .{ .word = trimmed_start, .rest = "", .has_rest = false };
}

fn renderSlashEntries(alloc: Allocator, registry: SlashRegistry, welcome_only: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var first = true;
    for (registry.commands) |spec| {
        if (registry.hidesFromMenu(spec)) continue;
        if (welcome_only) {
            if (!spec.show_in_welcome) continue;
            if (!first) try out.writer.writeAll("  ");
            first = false;
            try out.writer.writeAll(registry.commandText(spec));
            continue;
        }

        const entry = registry.helpEntry(spec) orelse continue;
        if (!first) try out.writer.writeByte(' ');
        first = false;
        try out.writer.writeAll(entry);
    }

    return try out.toOwnedSlice();
}

fn topLevelSpec(registry: TopLevelRegistry, kind: TopLevelKind) PackedTopLevelSpec {
    for (registry.specs) |spec| {
        if (spec.kind == kind) return spec;
    }
    unreachable;
}

fn slashSpecPtr(registry: SlashRegistry, kind: SlashKind) *const PackedSlashSpec {
    for (registry.commands) |*spec| {
        if (spec.kind == kind) return spec;
    }
    unreachable;
}

fn matchesPackedCommandToken(input: []const u8, primary: []const u8, aliases_bytes: []const u8) bool {
    if (std.mem.eql(u8, input, primary)) return true;
    var aliases: PackedWordIter = .{ .bytes = aliases_bytes };
    while (aliases.next()) |alias| {
        if (std.mem.eql(u8, input, alias)) return true;
    }

    if (input.len == 0) return false;
    const last = input[input.len - 1];
    if (last != ' ' and last != '\t') return false;

    const trimmed = std.mem.trimEnd(u8, input, " \t");
    if (std.mem.eql(u8, trimmed, primary)) return true;
    var trimmed_aliases: PackedWordIter = .{ .bytes = aliases_bytes };
    while (trimmed_aliases.next()) |alias| {
        if (std.mem.eql(u8, trimmed, alias)) return true;
    }
    return false;
}

fn normalizedTopLevelHelpWidth(columns: usize) usize {
    return if (columns == 0) top_level_help_default_width else columns;
}

fn maxTopLevelHelpUsageWidth(registry: TopLevelRegistry) usize {
    var width: usize = 0;
    for (registry.help_groups) |group| {
        for (registry.helpGroupEntries(group)) |entry| {
            if (entry.kind) |kind| {
                if (topLevelSpec(registry, kind).hidden_from_top_level_help) continue;
            }
            width = @max(width, entry.usage.len);
        }
    }
    return width;
}

fn maxTopLevelFlagUsageWidth(registry: TopLevelRegistry) usize {
    var width: usize = 0;
    for (registry.flags) |flag| {
        width = @max(width, flag.usage.len);
    }
    return width;
}

fn maxTopLevelResourceLabelWidth(registry: TopLevelRegistry) usize {
    const help_blob = registry.helpBlob();
    var width: usize = 0;
    for (registry.resources) |resource| {
        width = @max(width, display_width.visibleWidth(resource.label.slice(help_blob)));
    }
    return width;
}

fn writeTopLevelHelpEntry(writer: *std.Io.Writer, registry: TopLevelRegistry, entry: PackedHelpEntry, usage_width: usize, columns: usize, style: HelpStyle) !void {
    const spaces = "                                                                ";
    if (entry.kind) |kind| {
        if (topLevelSpec(registry, kind).hidden_from_top_level_help) return;
    }
    const help_blob = registry.helpBlob();
    const usage = entry.usage.slice(help_blob);
    const summary = entry.summary.optional(help_blob) orelse topLevelSpec(registry, entry.kind.?).summary.slice(help_blob);
    const padding = usage_width - usage.len + 2;
    var prefix_buf: [128]u8 = undefined;
    var continuation_buf: [96]u8 = undefined;
    const prefix = try std.mem.print(&prefix_buf, "  {s}{s}{s}{s}", .{ styleStart(style, .syntax), usage, styleEnd(style), spaces[0..padding] });
    const continuation = try std.mem.print(&continuation_buf, "  {s}", .{spaces[0 .. usage_width + 2]});
    try writeWrappedLine(writer, prefix, continuation, summary, columns);
}

fn writeTopLevelFlag(writer: *std.Io.Writer, blob: []const u8, flag: PackedFlag, usage_width: usize, columns: usize, style: HelpStyle) !void {
    const spaces = "                                                                ";
    const usage = flag.usage.slice(blob);
    const padding = usage_width - usage.len + 2;
    var prefix_buf: [160]u8 = undefined;
    var continuation_buf: [96]u8 = undefined;
    const prefix = try std.mem.print(&prefix_buf, "  {s}{s}{s}{s}", .{ styleStart(style, .syntax), usage, styleEnd(style), spaces[0..padding] });
    const continuation = try std.mem.print(&continuation_buf, "  {s}", .{spaces[0 .. usage_width + 2]});
    try writeWrappedLine(writer, prefix, continuation, flag.description.slice(blob), columns);
}

fn writeTopLevelExample(writer: *std.Io.Writer, blob: []const u8, example: PackedExample, columns: usize, style: HelpStyle) !void {
    try writeWrappedStyledLine(writer, "  ", "  ", example.command.slice(blob), columns, style, .syntax);
    try writeWrappedStyledLine(writer, "      ", "      ", example.description.slice(blob), columns, style, .muted);
    try writer.writeByte('\n');
}

fn writeTopLevelResource(writer: *std.Io.Writer, blob: []const u8, resource: PackedResource, label_width: usize, columns: usize, style: HelpStyle) !void {
    const spaces = "                                                                ";
    const label = resource.label.slice(blob);
    const padding = label_width - display_width.visibleWidth(label) + 2;
    var prefix_buf: [128]u8 = undefined;
    const prefix = try std.mem.print(&prefix_buf, "{s}{s}{s}{s}", .{ styleStart(style, .label), label, styleEnd(style), spaces[0..padding] });
    const value_role: HelpRole = if (resource.link) .link else .syntax;
    try writeWrappedStyledLine(writer, prefix, "  ", resource.value.slice(blob), columns, style, value_role);
}

fn writeSectionHeading(writer: *std.Io.Writer, style: HelpStyle, heading: []const u8) !void {
    try writer.writeByte('\n');
    try writeStyled(writer, style, .heading, heading);
    try writer.writeByte('\n');
}

fn writeStyled(writer: *std.Io.Writer, style: HelpStyle, role: HelpRole, text: []const u8) !void {
    try writeStyleStart(writer, style, role);
    try writer.writeAll(text);
    try writeStyleEnd(writer, style);
}

fn writeStyleStart(writer: *std.Io.Writer, style: HelpStyle, role: HelpRole) !void {
    try writer.writeAll(styleStart(style, role));
}

fn writeStyleEnd(writer: *std.Io.Writer, style: HelpStyle) !void {
    try writer.writeAll(styleEnd(style));
}

fn styleStart(style: HelpStyle, role: HelpRole) []const u8 {
    if (style == .plain) return "";
    return switch (role) {
        .brand => "\x1b[1m",
        .heading, .label => "\x1b[1m",
        .syntax => "\x1b[39m",
        .muted => "\x1b[38;5;243m",
        .link => "\x1b[4m",
    };
}

fn styleEnd(style: HelpStyle) []const u8 {
    return if (style == .ansi) "\x1b[0m" else "";
}

fn writeWrappedStyledLine(writer: *std.Io.Writer, prefix: []const u8, continuation_prefix: []const u8, text: []const u8, columns: usize, style: HelpStyle, role: HelpRole) !void {
    return writeWrappedLineDecorated(writer, prefix, continuation_prefix, text, columns, styleStart(style, role), styleEnd(style));
}

fn writeWrappedLine(writer: *std.Io.Writer, prefix: []const u8, continuation_prefix: []const u8, text: []const u8, columns: usize) !void {
    return writeWrappedLineDecorated(writer, prefix, continuation_prefix, text, columns, "", "");
}

fn writeWrappedLineDecorated(writer: *std.Io.Writer, prefix: []const u8, continuation_prefix: []const u8, text: []const u8, columns: usize, text_start: []const u8, text_end: []const u8) !void {
    const prefix_width = display_width.visibleWidthIgnoringAnsi(prefix);
    const continuation_width = display_width.visibleWidthIgnoringAnsi(continuation_prefix);
    var budget = if (columns > prefix_width) columns - prefix_width else 1;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    var line_width: usize = 0;

    try writer.writeAll(prefix);
    try writer.writeAll(text_start);
    while (words.next()) |word| {
        const word_width = display_width.visibleWidthIgnoringAnsi(word);
        if (line_width == 0) {
            try writer.writeAll(word);
            line_width = word_width;
            continue;
        }

        if (line_width + 1 + word_width <= budget) {
            try writer.writeByte(' ');
            try writer.writeAll(word);
            line_width += 1 + word_width;
            continue;
        }

        try writer.writeAll(text_end);
        try writer.writeByte('\n');
        try writer.writeAll(continuation_prefix);
        try writer.writeAll(text_start);
        budget = if (columns > continuation_width) columns - continuation_width else 1;
        try writer.writeAll(word);
        line_width = word_width;
    }
    try writer.writeAll(text_end);
    try writer.writeByte('\n');
}

fn writePadding(writer: *std.Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        try writer.writeByte(' ');
    }
}

fn topLevelTokenOccurrences(registry: TopLevelRegistry, token: []const u8) usize {
    var count: usize = 0;
    for (registry.specs) |spec| {
        if (std.mem.eql(u8, token, spec.token.slice(registry.blob))) count += 1;
        var aliases: PackedWordIter = .{ .bytes = spec.aliases.slice(registry.blob) };
        while (aliases.next()) |alias| {
            if (std.mem.eql(u8, token, alias)) count += 1;
        }
    }
    return count;
}

fn slashTokenOccurrences(registry: SlashRegistry, token: []const u8) usize {
    var count: usize = 0;
    for (registry.commands) |spec| {
        if (std.mem.eql(u8, token, registry.commandText(spec))) count += 1;
        var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
        while (aliases.next()) |alias| {
            if (std.mem.eql(u8, token, alias)) count += 1;
        }
    }
    return count;
}

fn topLevelIndexOccurrences(registry: TopLevelRegistry, kind: TopLevelKind) usize {
    var count: usize = 0;
    for (registry.help_groups) |group| {
        for (registry.helpGroupEntries(group)) |entry| {
            if (entry.kind == kind) count += 1;
        }
    }
    return count;
}

fn topLevelHelpContainsCommandToken(text: []const u8, token: []const u8) bool {
    var index: usize = 0;
    while (std.mem.find(u8, text[index..], token)) |relative| {
        const start = index + relative;
        const end = start + token.len;
        const before_ok = start == 0 or isTopLevelTokenBoundary(text[start - 1]);
        const after_ok = end == text.len or isTopLevelTokenBoundary(text[end]);
        if (before_ok and after_ok) return true;
        index = end;
    }
    return false;
}

fn isTopLevelTokenBoundary(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == ',' or byte == ':' or byte == '<' or byte == '>' or byte == '[' or byte == ']' or byte == '|';
}

fn expectAllLinesFit(text: []const u8, columns: usize) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidth(line) <= columns);
    }
}

fn testSlashRegistry() SlashRegistry {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.slash_registry;
}

fn testTopLevelRegistry() TopLevelRegistry {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.top_level_registry;
}

fn testTopLevelHelpText(alloc: Allocator) ![]u8 {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.renderTopLevelHelp(alloc, top_level_help_default_width, "9.8.7");
}

fn stripAnsiForTest(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        try out.writer.writeByte(text[index]);
        index += 1;
    }
    return out.toOwnedSlice();
}

fn lineContainsBoth(text: []const u8, first: []const u8, second: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, first) != null and std.mem.find(u8, line, second) != null) return true;
    }
    return false;
}

test "top-level matcher recognizes help aliases" {
    const registry = testTopLevelRegistry();
    try std.testing.expect(matchesTopLevel(registry, "help", .help));
    try std.testing.expect(matchesTopLevel(registry, "--help", .help));
    try std.testing.expect(matchesTopLevel(registry, "-h", .help));
    try std.testing.expect(!matchesTopLevel(registry, "wat", .help));
}

test "slash prefix matcher recognizes aliases and whitespace boundaries" {
    try std.testing.expectEqualStrings("/image", matchedSlashPrefix(testSlashRegistry(), "/image screenshot.png", .image).?);
    try std.testing.expectEqualStrings("/img", matchedSlashPrefix(testSlashRegistry(), "/img screenshot.png", .image).?);
    try std.testing.expect(matchedSlashPrefix(testSlashRegistry(), "/imagesx", .images) == null);
}

test "rendered top-level help is a complete CLI navigation page" {
    const text = try testTopLevelHelpText(std.testing.allocator);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.startsWith(u8, text, "𝒇x v9.8.7\nFast, native coding agent for the terminal."));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "𝒇x"));
    try std.testing.expect(std.mem.find(u8, text, "fx starts an interactive session by default.") != null);
    try std.testing.expect(std.mem.find(u8, text, "fx <command> [...flags] [...args]") != null);
    try std.testing.expect(std.mem.find(u8, text, "Commands:") != null);
    try std.testing.expect(std.mem.find(u8, text, "ask <prompt>") != null);
    try std.testing.expect(std.mem.find(u8, text, "Run one noninteractive request") != null);
    try std.testing.expect(std.mem.find(u8, text, "Draft or publish a GitHub issue") != null);
    try std.testing.expect(std.mem.find(u8, text, "credits|balance") != null);
    try std.testing.expect(std.mem.find(u8, text, "upgrade|update") != null);
    try std.testing.expect(std.mem.find(u8, text, "Sign in to a model provider") != null);
    try std.testing.expect(std.mem.find(u8, text, "Sign out of a model provider") != null);
    try std.testing.expect(std.mem.find(u8, text, "Choose the active model provider") != null);
    // `fx login --api-key` replaced the removed `fx setup`.
    try std.testing.expect(std.mem.find(u8, text, "Configure a Vercel AI Gateway API key") == null);
    try std.testing.expect(std.mem.find(u8, text, "login [provider] [--api-key]") != null);
    try std.testing.expect(std.mem.find(u8, text, "logout [provider] [--disconnect]") != null);
    try std.testing.expect(std.mem.find(u8, text, "Choose a Vercel AI Gateway team") != null);
    try std.testing.expect(std.mem.find(u8, text, "Show Vercel AI Gateway credits") != null);
    try std.testing.expect(std.mem.find(u8, text, "Sign in to Vercel or a selected provider") == null);
    try std.testing.expect(std.mem.find(u8, text, "Flags:") != null);
    try std.testing.expect(std.mem.find(u8, text, "--context-limit <spec>") != null);
    try std.testing.expect(std.mem.find(u8, text, "Set name=bytes|off; repeatable") != null);
    try std.testing.expect(std.mem.find(u8, text, "--add-dir <path>") != null);
    try std.testing.expect(std.mem.find(u8, text, "-c, --continue") != null);
    try std.testing.expect(std.mem.find(u8, text, "-r") != null);
    try std.testing.expect(std.mem.find(u8, text, "-c, -r, --continue") == null);
    try std.testing.expect(std.mem.find(u8, text, "--resume [last|<id>|<folder>]") != null);
    try std.testing.expect(std.mem.find(u8, text, "--resume-last") == null);
    try std.testing.expect(std.mem.find(u8, text, "-v, --version") != null);
    try std.testing.expect(std.mem.find(u8, text, "Must appear before the command. Accepted names:") == null);
    try std.testing.expect(std.mem.find(u8, text, "skill_description_bytes, skill_catalog_bytes") == null);
    try std.testing.expect(std.mem.find(u8, text, "FX_EXPERIMENTAL_WORKSPACE_ACCESS=1") == null);
    try std.testing.expect(std.mem.find(u8, text, "Supported for interactive, resume, ask, ACP, PR, and issue launches") == null);
    try std.testing.expect(std.mem.find(u8, text, "Examples:") != null);
    try std.testing.expect(std.mem.find(u8, text, "fx ask \"Explain the changes in this repository\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "fx session resume last") != null);
    try std.testing.expect(std.mem.find(u8, text, "session resume [last|id|folder]") != null);
    try std.testing.expect(std.mem.find(u8, text, "fx status --json") != null);
    try std.testing.expect(std.mem.find(u8, text, "Run `fx <command> --help` for command-specific usage and options.") != null);
    try std.testing.expect(std.mem.find(u8, text, "command-specific options and examples") == null);
    try std.testing.expect(std.mem.find(u8, text, "Run `/help` inside an interactive session for slash commands.") != null);
    try std.testing.expect(std.mem.find(u8, text, "Learn more about fx:  https://fx.sh/docs") != null);
    try std.testing.expect(std.mem.find(u8, text, "\nReport a problem:     run `/feedback` inside fx\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "\n\n\nRun `fx <command> --help`") == null);
    try std.testing.expect(std.mem.find(u8, text, "Start:") == null);
    try std.testing.expect(std.mem.find(u8, text, "  Work      ") == null);
    try std.testing.expect(std.mem.find(u8, text, "More:") == null);
    try std.testing.expect(std.mem.find(u8, text, "resume [last|<id>] [--record]") == null);
    try std.testing.expect(std.mem.find(u8, text, "session migrate <id>|--id <id>") == null);
}

test "top-level help summary overrides do not change command-specific help" {
    const login = try renderTopLevelCommandHelp(std.testing.allocator, testTopLevelRegistry(), .login);
    defer std.testing.allocator.free(login);

    try std.testing.expect(std.mem.find(u8, login, "Sign in to Vercel or a selected provider") != null);
    try std.testing.expect(std.mem.find(u8, login, "Sign in to a model provider") == null);
}

test "terminal top-level help adds styling without changing visible content" {
    const plain = try renderTopLevelHelp(std.testing.allocator, testTopLevelRegistry(), top_level_help_default_width, "9.8.7");
    defer std.testing.allocator.free(plain);
    const terminal = try renderTopLevelHelpWithStyle(std.testing.allocator, testTopLevelRegistry(), top_level_help_default_width, "9.8.7", .ansi);
    defer std.testing.allocator.free(terminal);
    const stripped = try stripAnsiForTest(std.testing.allocator, terminal);
    defer std.testing.allocator.free(stripped);

    try std.testing.expect(std.mem.find(u8, plain, "\x1b[") == null);
    try std.testing.expect(std.mem.startsWith(u8, terminal, "\x1b[1m𝒇x\x1b[0m"));
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[1mUsage:\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[39mask <prompt>\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[38;5;243mFast, native coding agent") != null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[4mhttps://fx.sh/docs\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[39mrun `/feedback` inside fx\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[38;5;252m") == null);
    try std.testing.expect(std.mem.find(u8, terminal, "\x1b[38;5;245m") == null);
    try std.testing.expectEqualStrings(plain, stripped);
}

test "top-level help renders flags as compact aligned rows" {
    const wide = try renderTopLevelHelp(std.testing.allocator, testTopLevelRegistry(), 120, "9.8.7");
    defer std.testing.allocator.free(wide);
    const narrow = try renderTopLevelHelp(std.testing.allocator, testTopLevelRegistry(), 60, "9.8.7");
    defer std.testing.allocator.free(narrow);

    try std.testing.expect(lineContainsBoth(wide, "--context-limit <spec>", "Set name=bytes|off; repeatable"));
    try std.testing.expect(lineContainsBoth(wide, "--add-dir <path>", "Add a workspace directory; repeatable"));
    try std.testing.expect(lineContainsBoth(wide, "-c, --continue", "Resume the remembered workspace session"));
    try std.testing.expect(lineContainsBoth(wide, "-r, --resume [last|<id>|<folder>]", "Pick a saved session, or resume the latest or an exact ID"));
    try std.testing.expect(std.mem.find(u8, wide, "Print the fx version and exit\n\nExamples:") != null);
    try std.testing.expect(std.mem.find(u8, wide, "List available models\n\n  teams") != null);
    try std.testing.expect(std.mem.find(u8, wide, "Show Vercel AI Gateway credits\n\n  usage") != null);
    try expectAllLinesFit(narrow, 60);
}

test "command help lists subcommands under Commands, nested words with their parent" {
    const specs = [_]TopLevelSpec{.{
        .kind = .mcp,
        .token = "mcp",
        .usage = "mcp <command> ...",
        .summary = "Manage MCP servers",
        .subcommands = &.{
            .{ .usage = "list", .description = "List servers" },
            .{ .usage = "trust", .description = "", .subcommands = &.{
                .{ .usage = "approve NAME", .description = "Approve a server" },
                .{ .usage = "reset", .description = "Forget approvals" },
            } },
        },
    }};
    const registry = TopLevelRegistry.fromSpec(.{ .specs = &specs, .description = "", .interactive_hint = "" });
    const text = try renderTopLevelCommandHelp(std.testing.allocator, registry, .mcp);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text,
        \\Commands:
        \\  list                List servers
        \\  trust approve NAME  Approve a server
        \\  trust reset         Forget approvals
        \\
    ) != null);
    try std.testing.expectEqualStrings("set", (SubcommandDoc{ .usage = "set <key> <value>", .description = "" }).name());
    try std.testing.expect((SubcommandDoc{ .usage = "get <key>", .description = "" }).takesSettingKey());
    try std.testing.expect(!(SubcommandDoc{ .usage = "add PATH", .description = "" }).takesSettingKey());
}

test "top-level help hides developer recording surfaces" {
    const text = try renderTopLevelHelp(std.testing.allocator, testTopLevelRegistry(), 120, "9.8.7");
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "--record") == null);
    try std.testing.expect(std.mem.find(u8, text, "replay <tape>") == null);

    const replay = try renderTopLevelCommandHelp(std.testing.allocator, testTopLevelRegistry(), .replay);
    defer std.testing.allocator.free(replay);
    try std.testing.expect(std.mem.find(u8, replay, "fx replay") != null);
}

test "default top-level help styles fit the startup buffer" {
    const builtin_commands = @import("../../builtins/commands.zig");
    for ([_]HelpStyle{ .plain, .ansi }) |style| {
        const text = try renderTopLevelHelpWithStyle(std.testing.allocator, testTopLevelRegistry(), top_level_help_default_width, "9.8.7", style);
        defer std.testing.allocator.free(text);

        try std.testing.expect(text.len <= builtin_commands.top_level_help_fast_buffer_bytes);
    }
}

test "per-command help renders header usage options and details" {
    const text = try renderTopLevelCommandHelp(std.testing.allocator, testTopLevelRegistry(), .permissions);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "fx permissions\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Usage:\n  fx permissions [--json]") != null);
    try std.testing.expect(std.mem.find(u8, text, "Options:") != null);
    try std.testing.expect(std.mem.find(u8, text, "--json") != null);
    try std.testing.expect(std.mem.find(u8, text, "Modes:") != null);
}

test "per-command help preserves long resume usage without debug recording" {
    const text = try renderTopLevelCommandHelp(std.testing.allocator, testTopLevelRegistry(), .@"resume");
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "Usage:\n  fx session resume [last|<id>|<folder>] | -r, --resume [last|<id>|<folder>] | --continue | -c") != null);
    try std.testing.expect(std.mem.find(u8, text, "Options:") != null);
    try std.testing.expect(std.mem.find(u8, text, "--record") == null);
}

test "ACP help documents accepted options" {
    const text = try renderTopLevelCommandHelp(std.testing.allocator, testTopLevelRegistry(), .acp);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "fx acp\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Usage:\n  fx acp [--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast] [--log-file <path>] [login]") != null);
    try std.testing.expect(std.mem.find(u8, text, "--model <id>") != null);
    try std.testing.expect(std.mem.find(u8, text, "--effort <level>") != null);
    try std.testing.expect(std.mem.find(u8, text, "--log-file <path>") != null);
    // The login a client's terminal auth method runs.
    try std.testing.expect(std.mem.find(u8, text, "With login, fx runs the sign-in an ACP client's terminal auth method starts, then exits.") != null);
    // ACP sessions don't apply gateway provider routing.
    try std.testing.expect(std.mem.find(u8, text, "--provider-order") == null);
}

test "hidden top-level commands do not reserve help usage width" {
    const registry = testTopLevelRegistry();
    var visible_width: usize = 0;
    var all_width: usize = 0;
    for (registry.help_groups) |group| {
        for (registry.helpGroupEntries(group)) |entry| {
            all_width = @max(all_width, entry.usage.len);
            if (entry.kind) |kind| {
                if (topLevelSpec(registry, kind).hidden_from_top_level_help) continue;
            }
            visible_width = @max(visible_width, entry.usage.len);
        }
    }
    try std.testing.expectEqual(visible_width, maxTopLevelHelpUsageWidth(registry));
    try std.testing.expect(all_width >= visible_width);
}

test "slash completion matches prefix and aliases" {
    try std.testing.expectEqualStrings("/help", firstSlashCompletion(testSlashRegistry(), "/he").?);
    try std.testing.expectEqualStrings("/clear", firstSlashCompletion(testSlashRegistry(), "/cl").?);
    try std.testing.expectEqualStrings("/reset", firstSlashCompletion(testSlashRegistry(), "/res").?);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "/help") == null);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "hello") == null);
    try std.testing.expect(firstSlashCompletion(testSlashRegistry(), "") == null);
}

test "slash completion ranks exact prefix and substring command matches" {
    const specs = [_]SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename session", .presentation_category = .session },
        .{ .kind = .model, .command = "/model", .help_entry = "/model <id>", .completion_description = "choose model", .presentation_category = .model },
    };
    const registry = SlashRegistry.fromSpecs(&specs);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/model"));
    try std.testing.expectEqualStrings("/model", nthSlashCompletion(registry, "/model", 0).?);
    try std.testing.expectEqualStrings("choose model", nthSlashCompletionDescription(registry, "/model", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/mo"));
    try std.testing.expectEqualStrings("/model", nthSlashCompletion(registry, "/mo", 0).?);

    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/name"));
    try std.testing.expectEqualStrings("/rename", nthSlashCompletion(registry, "/name", 0).?);
    try std.testing.expectEqual(SlashPresentationCategory.session, nthSlashCompletionCategory(registry, "/name", 0).?);

    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(registry, "/missing"));
    try std.testing.expect(nthSlashCompletion(registry, "/missing", 0) == null);
}

test "Enter keeps the words typed after a command a completion would drop" {
    const specs = [_]SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename [title]", .completion_description = "rename session", .presentation_category = .session, .has_args = true, .accepts_payload = true },
        .{ .kind = .model, .command = "/model", .help_entry = "/model <id>", .completion_description = "choose model", .presentation_category = .model },
    };
    const registry = SlashRegistry.fromSpecs(&specs);

    // Every word of `name` matches `/rename`, so the menu still offers it.
    try std.testing.expect(slashCompletionCount(registry, "/rename name") > 0);
    for ([_][]const u8{ "/rename name", "/rename \"\"", "/rename re a e", "  /rename me" }) |typed| {
        try std.testing.expectEqualStrings(typed, resolveSlashSubmission(registry, typed, 0));
    }
    // A prefix still becomes the command it completes, and so do spaces alone.
    try std.testing.expectEqualStrings("/rename", resolveSlashSubmission(registry, "/ren", 0));
    try std.testing.expectEqualStrings("/rename", resolveSlashSubmission(registry, "/rename ", 0));
    try std.testing.expectEqualStrings("/missing title", resolveSlashSubmission(registry, "/missing title", 0));
}

test "slash completion exposes interactive resume" {
    try std.testing.expectEqualStrings("/resume", nthSlashCompletion(testSlashRegistry(), "/resume", 0).?);
}

test "top-level slash completion metadata is complete" {
    const registry = testSlashRegistry();
    for (registry.commands) |spec| {
        if (spec.help_entry.isNull()) continue;
        const desc = registry.completionDescription(spec);
        try std.testing.expect(desc != null);
        try std.testing.expect(desc.?.len > 0);
        try std.testing.expect(spec.presentation_category != null);
    }
}

test "slash completion categories follow canonical entries" {
    const registry = testSlashRegistry();
    try std.testing.expectEqual(SlashPresentationCategory.general, nthSlashCompletionCategory(registry, "/he", 0).?);
    try std.testing.expectEqual(SlashPresentationCategory.account, nthSlashCompletionCategory(registry, "/us", 0).?);
    try std.testing.expectEqualStrings("General", SlashPresentationCategory.general.label());
    try std.testing.expect(nthSlashCompletionCategory(registry, "/permissions ", 0) == null);
}

test "/theme completes the app's theme list with its descriptions" {
    const themes = [_]ArgumentCompletion{
        .{ .full = "/theme off", .description = "the terminal's own colors" },
        .{ .full = "/theme geist", .description = "grays and teal" },
        .{ .full = "/theme dotmatrix", .description = "olive greens" },
    };
    var registry = testSlashRegistry();
    registry.argument_groups = .{ &.{}, &.{}, &themes };
    try std.testing.expectEqual(@as(usize, 3), slashCompletionCount(registry, "/theme "));
    try std.testing.expectEqualStrings("/theme off", nthSlashCompletion(registry, "/theme ", 0).?);
    try std.testing.expectEqualStrings("off", nthSlashCompletionLabel(registry, "/theme ", 0).?);
    try std.testing.expectEqualStrings("grays and teal", nthSlashCompletionDescription(registry, "/theme ", 1).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/theme do"));
    try std.testing.expectEqualStrings("dotmatrix", nthSlashCompletionLabel(registry, "/theme do", 0).?);
    try std.testing.expectEqual("/theme ".len, argCompletionAnchor("/theme be"));
    try std.testing.expect(nthSlashCompletionCategory(registry, "/theme ", 0) == null);
}

test "help catalog groups visible commands and searches all command metadata" {
    const registry = testSlashRegistry();

    try std.testing.expectEqual(@as(usize, 45), helpCatalogCount(registry, ""));
    try std.testing.expectEqual(@as(usize, 44), helpCatalogCount(registry.withoutMonitorInMenu(), ""));
    try std.testing.expectEqualStrings("/help", registry.commandText(helpCatalogSpecAt(registry, "", 0).?.*));
    try std.testing.expectEqual(@as(usize, 5), helpCatalogCategoryCount(registry, "", .general));
    try std.testing.expectEqual(@as(usize, 4), helpCatalogCount(registry, "appearance"));
    try std.testing.expectEqualStrings("/paste", registry.commandText(helpCatalogSpecAt(registry, "clipboard", 0).?.*));
}

test "withoutMonitorInMenu hides /monitor from /help and completion while still routing /monitor" {
    const full = testSlashRegistry();
    const hidden = full.withoutMonitorInMenu();

    try std.testing.expectEqual(@as(usize, 1), helpCatalogCount(full, "monitor"));
    try std.testing.expectEqual(@as(usize, 0), helpCatalogCount(hidden, "monitor"));
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(hidden, "/mon"));
    try std.testing.expect(firstSlashCompletion(hidden, "/mon") == null);
    try std.testing.expect(!slashCompletionHasArgs(hidden, "/monitor"));

    // Direct typing still matches so /monitor can print the enable hint.
    const exact = hidden.matchExact("/monitor") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.monitor, exact.command.kind);
    try std.testing.expect(matchedSlashPrefix(hidden, "/monitor stop mon-1", .monitor) != null);
}

test "a help menu move starts from the rows a short terminal draws" {
    const registry = testSlashRegistry();
    var menu: HelpMenu = .{};
    menu.open();
    try std.testing.expect(helpCatalogCountForCategory(registry, menu.category, "") >= 6);

    // Opened on the fifth command with six rows, the window starts at 0;
    // three rows draw it from the third. Up stays inside the drawn rows.
    menu.selected_index = 4;
    try std.testing.expect(menu.move(registry, "", -1, 3));
    try std.testing.expectEqual(@as(usize, 3), menu.selected_index);
    try std.testing.expectEqual(@as(usize, 2), menu.window_start);
}

test "help menu selection follows the filtered catalog without executing commands" {
    const registry = testSlashRegistry();
    var menu: HelpMenu = .{};

    menu.open();
    try std.testing.expect(menu.active);
    try std.testing.expect(menu.move(registry, "session", 1, 4));
    try std.testing.expectEqual(@as(usize, 1), menu.selected_index);
    try std.testing.expect(menu.selectedSpec(registry, "session") != null);

    menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 0), menu.selected_index);
    try std.testing.expect(menu.selectedSpec(registry, "no command can match this query") == null);

    menu.close();
    try std.testing.expect(!menu.active);
}

test "completion command matcher returns primary or alias" {
    const registry = testSlashRegistry();
    const help_spec = registry.commands[0];
    try std.testing.expectEqualStrings("/help", matchedCompletionCommand(registry, help_spec, "/").?);
    try std.testing.expectEqualStrings("/help", matchedCompletionCommand(registry, help_spec, "/he").?);
    try std.testing.expect(matchedCompletionCommand(registry, help_spec, "/cl") == null);
}

test "rendered slash summaries include aliases and welcome entries" {
    const help_text = try renderSlashHelp(std.testing.allocator, testSlashRegistry());
    defer std.testing.allocator.free(help_text);
    try std.testing.expect(std.mem.find(u8, help_text, "/image <path> (/img)") != null);

    const welcome_text = try renderSlashWelcome(std.testing.allocator, testSlashRegistry());
    defer std.testing.allocator.free(welcome_text);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/quit") != null);
}

test "top-level specs cover every TopLevelKind" {
    const registry = testTopLevelRegistry();
    var seen: [@typeInfo(TopLevelKind).@"enum".field_names.len]bool = @splat(false);
    for (registry.specs) |spec| {
        const index = @backingInt(spec.kind);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    inline for (@typeInfo(TopLevelKind).@"enum".field_values) |field_value| {
        const kind: TopLevelKind = @fromBackingInt(@intCast(field_value));
        try std.testing.expect(seen[@backingInt(kind)]);
        try std.testing.expect(topLevelUsage(registry, kind).len > 0);
    }
}

test "slash specs cover every SlashKind" {
    var seen: [@typeInfo(SlashKind).@"enum".field_names.len]bool = @splat(false);
    const registry = testSlashRegistry();
    for (registry.commands) |spec| {
        const index = @backingInt(spec.kind);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    inline for (@typeInfo(SlashKind).@"enum".field_values) |field_value| {
        const kind: SlashKind = @fromBackingInt(@intCast(field_value));
        try std.testing.expect(seen[@backingInt(kind)]);
        _ = slashSpecPtr(registry, kind);
    }
}

test "child chat slash registry exposes only locally handled commands" {
    var storage: [child_chat_slash_command_count]PackedSlashSpec = undefined;
    const child = childChatSlashRegistry(testSlashRegistry(), &storage);

    try std.testing.expectEqual(@as(usize, 3), child.commands.len);
    try std.testing.expect(matchesSlashExact(child, "/quit", .quit));
    try std.testing.expect(matchesSlashExact(child, "/model", .model));
    try std.testing.expect(child.matchExact("/models") == null);
    try std.testing.expect(matchesSlashExact(child, "/skills", .skills));
    try std.testing.expect(child.matchExact("/help") == null);
}

test "interactive model command has no plural spelling" {
    const registry = testSlashRegistry();
    try std.testing.expect(registry.matchExact("/model") != null);
    try std.testing.expect(registry.matchExact("/models") == null);
}

test "default slash registry resolves primary commands and aliases" {
    const registry = testSlashRegistry();
    const image = registry.lookup("/img") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.image, image.kind);

    const quit = registry.matchExact("/exit\t") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.quit, quit.command.kind);
    try std.testing.expectEqualStrings("/exit", quit.token);

    const model = registry.matchEntryPrefix("/model\tmodel-id", slashSpecPtr(registry, .model)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("/model", model);

    try std.testing.expect(registry.matchEntryPrefix("/model\nmodel-id", slashSpecPtr(registry, .model)) == null);
}

test "top-level specs keep unique tokens and aliases" {
    const registry = testTopLevelRegistry();
    for (registry.specs) |spec| {
        try std.testing.expectEqual(@as(usize, 1), topLevelTokenOccurrences(registry, spec.token.slice(registry.blob)));
        var aliases: PackedWordIter = .{ .bytes = spec.aliases.slice(registry.blob) };
        while (aliases.next()) |alias| {
            try std.testing.expectEqual(@as(usize, 1), topLevelTokenOccurrences(registry, alias));
        }
    }
}

test "top-level help index covers visible commands once" {
    const registry = testTopLevelRegistry();
    for (registry.specs) |spec| {
        const expected: usize = if (spec.hidden_from_top_level_help) 0 else 1;
        try std.testing.expectEqual(expected, topLevelIndexOccurrences(registry, spec.kind));
    }
}

test "slash specs keep unique commands and aliases" {
    const registry = testSlashRegistry();
    for (registry.commands) |spec| {
        try std.testing.expectEqual(@as(usize, 1), slashTokenOccurrences(registry, registry.commandText(spec)));
        var aliases: PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
        while (aliases.next()) |alias| {
            try std.testing.expectEqual(@as(usize, 1), slashTokenOccurrences(registry, alias));
        }
    }
}

test "slash prefix matcher accepts tab boundary and rejects newline boundary" {
    try std.testing.expectEqualStrings("/image", matchedSlashPrefix(testSlashRegistry(), "/image\tshot.png", .image).?);
    try std.testing.expect(matchedSlashPrefix(testSlashRegistry(), "/image\nshot.png", .image) == null);
}

test "slash completion prefix normalizes leading whitespace and preserves argument queries" {
    const registry = testSlashRegistry();

    try std.testing.expectEqualStrings("/he", slashCompletionPrefix(registry, "\n   /he").?);
    try std.testing.expectEqualStrings("/resume-helper", slashCompletionPrefix(registry, "/resume-helper").?);
    try std.testing.expectEqualStrings("/not-a-command ", slashCompletionPrefix(registry, "/not-a-command ").?);
}

test "slash completion prefix yields to no-argument command submission" {
    const registry = testSlashRegistry();

    try std.testing.expectEqualStrings("/resume", slashCompletionPrefix(registry, "/resume").?);
    try std.testing.expect(slashCompletionPrefix(registry, "/resume ") == null);
    try std.testing.expect(slashCompletionPrefix(registry, "\n\t/resume\nignored") == null);
    try std.testing.expect(slashCompletionPrefix(registry, "/exit\t") == null);
}

test "slash completions include allowlist staged arguments" {
    try std.testing.expectEqual(@as(usize, 6), slashCompletionCount(testSlashRegistry(), "/allowlist "));
    try std.testing.expectEqualStrings("/allowlist view", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 0).?);
    try std.testing.expectEqualStrings("/allowlist add", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 1).?);
    try std.testing.expectEqualStrings("/allowlist remove", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 2).?);
    try std.testing.expectEqualStrings("/allowlist reset", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 3).?);
    try std.testing.expectEqualStrings("/allowlist workspace", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 4).?);
    try std.testing.expectEqualStrings("/allowlist global", nthSlashCompletion(testSlashRegistry(), "/allowlist ", 5).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist a"));
    try std.testing.expectEqualStrings("/allowlist add", nthSlashCompletion(testSlashRegistry(), "/allowlist a", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist v"));
    try std.testing.expectEqualStrings("/allowlist view", nthSlashCompletion(testSlashRegistry(), "/allowlist v", 0).?);
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/allowlist re"));
    try std.testing.expectEqualStrings("/allowlist remove", nthSlashCompletion(testSlashRegistry(), "/allowlist re", 0).?);
    try std.testing.expectEqualStrings("/allowlist reset", nthSlashCompletion(testSlashRegistry(), "/allowlist re", 1).?);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(testSlashRegistry(), "/allowlist nope "));

    try std.testing.expectEqual(@as(usize, 4), slashCompletionCount(testSlashRegistry(), "/allowlist add "));
    try std.testing.expectEqualStrings("/allowlist add command", nthSlashCompletion(testSlashRegistry(), "/allowlist add ", 0).?);
    try std.testing.expectEqualStrings("/allowlist add tool", nthSlashCompletion(testSlashRegistry(), "/allowlist add ", 1).?);
    try std.testing.expectEqualStrings("/allowlist add url", nthSlashCompletion(testSlashRegistry(), "/allowlist add ", 2).?);
    try std.testing.expectEqualStrings("/allowlist add web-fetch-domain", nthSlashCompletion(testSlashRegistry(), "/allowlist add ", 3).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist add u"));
    try std.testing.expectEqualStrings("/allowlist add url", nthSlashCompletion(testSlashRegistry(), "/allowlist add u", 0).?);
    try std.testing.expectEqual(@as(usize, allowlist_add_tool_source.len), slashCompletionCount(testSlashRegistry(), "/allowlist add tool "));
    try std.testing.expectEqualStrings("/allowlist add tool read_file", nthSlashCompletion(testSlashRegistry(), "/allowlist add tool ", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist add tool write"));
    try std.testing.expectEqualStrings("/allowlist add tool write_file", nthSlashCompletion(testSlashRegistry(), "/allowlist add tool write", 0).?);

    try std.testing.expectEqual(@as(usize, 4), slashCompletionCount(testSlashRegistry(), "/allowlist remove "));
    try std.testing.expectEqualStrings("/allowlist remove command", nthSlashCompletion(testSlashRegistry(), "/allowlist remove ", 0).?);
    try std.testing.expectEqualStrings("/allowlist remove tool", nthSlashCompletion(testSlashRegistry(), "/allowlist remove ", 1).?);
    try std.testing.expectEqualStrings("/allowlist remove url", nthSlashCompletion(testSlashRegistry(), "/allowlist remove ", 2).?);
    try std.testing.expectEqualStrings("/allowlist remove web-fetch-domain", nthSlashCompletion(testSlashRegistry(), "/allowlist remove ", 3).?);
    try std.testing.expectEqual(@as(usize, allowlist_remove_tool_source.len), slashCompletionCount(testSlashRegistry(), "/allowlist remove tool "));
    try std.testing.expectEqualStrings("/allowlist remove tool read_file", nthSlashCompletion(testSlashRegistry(), "/allowlist remove tool ", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist remove tool skill"));
    try std.testing.expectEqualStrings("/allowlist remove tool skill", nthSlashCompletion(testSlashRegistry(), "/allowlist remove tool skill", 0).?);

    try std.testing.expectEqual(@as(usize, 5), slashCompletionCount(testSlashRegistry(), "/allowlist reset "));
    try std.testing.expectEqualStrings("/allowlist reset commands", nthSlashCompletion(testSlashRegistry(), "/allowlist reset ", 0).?);
    try std.testing.expectEqualStrings("/allowlist reset tools", nthSlashCompletion(testSlashRegistry(), "/allowlist reset ", 1).?);
    try std.testing.expectEqualStrings("/allowlist reset urls", nthSlashCompletion(testSlashRegistry(), "/allowlist reset ", 2).?);
    try std.testing.expectEqualStrings("/allowlist reset web-fetch-domains", nthSlashCompletion(testSlashRegistry(), "/allowlist reset ", 3).?);
    try std.testing.expectEqualStrings("/allowlist reset all", nthSlashCompletion(testSlashRegistry(), "/allowlist reset ", 4).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/allowlist reset c"));
    try std.testing.expectEqualStrings("/allowlist reset commands", nthSlashCompletion(testSlashRegistry(), "/allowlist reset c", 0).?);

    try std.testing.expectEqual(@as(usize, 3), slashCompletionCount(testSlashRegistry(), "/allowlist view "));
    try std.testing.expectEqualStrings("/allowlist view effective", nthSlashCompletion(testSlashRegistry(), "/allowlist view ", 0).?);
    try std.testing.expectEqualStrings("/allowlist view workspace", nthSlashCompletion(testSlashRegistry(), "/allowlist view ", 1).?);
    try std.testing.expectEqualStrings("/allowlist view global", nthSlashCompletion(testSlashRegistry(), "/allowlist view ", 2).?);

    try std.testing.expectEqual(@as(usize, 3), slashCompletionCount(testSlashRegistry(), "/allowlist global "));
    try std.testing.expectEqualStrings("/allowlist global add", nthSlashCompletion(testSlashRegistry(), "/allowlist global ", 0).?);
    try std.testing.expectEqualStrings("/allowlist global remove", nthSlashCompletion(testSlashRegistry(), "/allowlist global ", 1).?);
    try std.testing.expectEqualStrings("/allowlist global reset", nthSlashCompletion(testSlashRegistry(), "/allowlist global ", 2).?);
    try std.testing.expectEqual(@as(usize, 4), slashCompletionCount(testSlashRegistry(), "/allowlist global add "));
    try std.testing.expectEqualStrings("/allowlist global add command", nthSlashCompletion(testSlashRegistry(), "/allowlist global add ", 0).?);
    try std.testing.expectEqual(@as(usize, allowlist_add_tool_source.len), slashCompletionCount(testSlashRegistry(), "/allowlist global add tool "));
    try std.testing.expectEqualStrings("/allowlist global add tool read_file", nthSlashCompletion(testSlashRegistry(), "/allowlist global add tool ", 0).?);
    try std.testing.expectEqual(@as(usize, 5), slashCompletionCount(testSlashRegistry(), "/allowlist workspace reset "));
    try std.testing.expectEqualStrings("/allowlist workspace reset all", nthSlashCompletion(testSlashRegistry(), "/allowlist workspace reset ", 4).?);
}

test "slash completions include web_fetch allowlist domain forms" {
    try std.testing.expectEqualStrings("/allowlist add web-fetch-domain", nthSlashCompletion(testSlashRegistry(), "/allowlist add web-", 0).?);
    try std.testing.expectEqualStrings("web-fetch-domain", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist add web-", 0).?);
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist add web-fetch-domain"));

    try std.testing.expectEqualStrings("/allowlist remove web-fetch-domain", nthSlashCompletion(testSlashRegistry(), "/allowlist remove web-", 0).?);
    try std.testing.expectEqualStrings("web-fetch-domain", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist remove web-", 0).?);
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist remove web-fetch-domain"));

    try std.testing.expectEqualStrings("/allowlist reset web-fetch-domains", nthSlashCompletion(testSlashRegistry(), "/allowlist reset web-", 0).?);
    try std.testing.expectEqualStrings("web-fetch-domains", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist reset web-", 0).?);
    try std.testing.expect(!slashCompletionHasArgs(testSlashRegistry(), "/allowlist reset web-fetch-domains"));
}

test "allowlist staged completions with more arguments append space on tab" {
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist add"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist remove"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist reset"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist add command"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist remove url"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist global"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist global add"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist workspace remove tool"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/allowlist view"));
    try std.testing.expect(!slashCompletionHasArgs(testSlashRegistry(), "/allowlist view global"));
    try std.testing.expect(!slashCompletionHasArgs(testSlashRegistry(), "/allowlist reset all"));
}

test "workspace completions expose actions and keep path actions open" {
    try std.testing.expectEqual(@as(usize, 4), slashCompletionCount(testSlashRegistry(), "/workspace "));
    try std.testing.expectEqualStrings("/workspace list", nthSlashCompletion(testSlashRegistry(), "/workspace ", 0).?);
    try std.testing.expectEqualStrings("/workspace add", nthSlashCompletion(testSlashRegistry(), "/workspace a", 0).?);
    try std.testing.expectEqualStrings("add", nthSlashCompletionLabel(testSlashRegistry(), "/workspace a", 0).?);
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/workspace add"));
    try std.testing.expect(slashCompletionHasArgs(testSlashRegistry(), "/workspace remove"));
    try std.testing.expect(!slashCompletionHasArgs(testSlashRegistry(), "/workspace clear"));
}

test "slash completions include sound controls" {
    try std.testing.expectEqual(@as(usize, 3), slashCompletionCount(testSlashRegistry(), "/sound "));
    try std.testing.expectEqualStrings("/sound on", nthSlashCompletion(testSlashRegistry(), "/sound ", 0).?);
    try std.testing.expectEqualStrings("/sound off", nthSlashCompletion(testSlashRegistry(), "/sound ", 1).?);
    try std.testing.expectEqualStrings("/sound max", nthSlashCompletion(testSlashRegistry(), "/sound ", 2).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/sound of"));
    try std.testing.expectEqualStrings("off", nthSlashCompletionLabel(testSlashRegistry(), "/sound of", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/sound ma"));
    try std.testing.expectEqualStrings("max", nthSlashCompletionLabel(testSlashRegistry(), "/sound ma", 0).?);
    try std.testing.expectEqual(@as(usize, "/sound ".len), argCompletionAnchor("/sound "));
}

test "slash completions list permission modes and rule management" {
    try std.testing.expectEqual(@as(usize, 6), slashCompletionCount(testSlashRegistry(), "/permissions "));
    try std.testing.expectEqualStrings("/permissions ask", nthSlashCompletion(testSlashRegistry(), "/permissions ", 0).?);
    try std.testing.expectEqualStrings("/permissions auto", nthSlashCompletion(testSlashRegistry(), "/permissions ", 1).?);
    try std.testing.expectEqualStrings("/permissions remember", nthSlashCompletion(testSlashRegistry(), "/permissions ", 2).?);
    try std.testing.expectEqualStrings("/permissions revoke", nthSlashCompletion(testSlashRegistry(), "/permissions ", 3).?);
    try std.testing.expectEqualStrings("/permissions full-access", nthSlashCompletion(testSlashRegistry(), "/permissions ", 4).?);
    try std.testing.expectEqualStrings("/permissions reset", nthSlashCompletion(testSlashRegistry(), "/permissions ", 5).?);
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/permissions a"));
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/permissions as"));
    try std.testing.expectEqualStrings("/permissions ask", nthSlashCompletion(testSlashRegistry(), "/permissions as", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/permissions au"));
    try std.testing.expectEqualStrings("/permissions auto", nthSlashCompletion(testSlashRegistry(), "/permissions au", 0).?);
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry(), "/permissions f"));
    try std.testing.expectEqualStrings("/permissions full-access", nthSlashCompletion(testSlashRegistry(), "/permissions f", 0).?);
    try std.testing.expectEqual(@as(usize, 3), slashCompletionCount(testSlashRegistry(), "/permissions r"));
    try std.testing.expectEqualStrings("/permissions remember", nthSlashCompletion(testSlashRegistry(), "/permissions r", 0).?);
    try std.testing.expectEqualStrings("/permissions revoke", nthSlashCompletion(testSlashRegistry(), "/permissions r", 1).?);
    try std.testing.expectEqualStrings("/permissions reset", nthSlashCompletion(testSlashRegistry(), "/permissions r", 2).?);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(testSlashRegistry(), "/permissions x"));
}

test "slash completion labels strip argument prefixes" {
    try std.testing.expectEqualStrings("ask", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 0).?);
    try std.testing.expectEqualStrings("auto", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 1).?);
    try std.testing.expectEqualStrings("remember", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 2).?);
    try std.testing.expectEqualStrings("revoke", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 3).?);
    try std.testing.expectEqualStrings("full-access", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 4).?);
    try std.testing.expectEqualStrings("reset", nthSlashCompletionLabel(testSlashRegistry(), "/permissions ", 5).?);
    try std.testing.expectEqualStrings("view", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist ", 0).?);
    try std.testing.expectEqualStrings("add", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist ", 1).?);
    try std.testing.expectEqualStrings("command", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist add ", 0).?);
    try std.testing.expectEqualStrings("write_file", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist add tool write", 0).?);
    try std.testing.expectEqualStrings("url", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist remove u", 0).?);
    try std.testing.expectEqualStrings("read_file", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist remove tool ", 0).?);
    try std.testing.expectEqualStrings("commands", nthSlashCompletionLabel(testSlashRegistry(), "/allowlist reset c", 0).?);
    try std.testing.expectEqualStrings("/help", nthSlashCompletionLabel(testSlashRegistry(), "/he", 0).?);
}

test "slash completion descriptions follow completion matches" {
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/mo"));
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(testSlashRegistry().withoutMonitorInMenu(), "/mo"));
    try std.testing.expectEqualStrings("/model", nthSlashCompletion(testSlashRegistry(), "/mo", 0).?);
    try std.testing.expectEqualStrings("choose what model and reasoning effort to use", nthSlashCompletionDescription(testSlashRegistry(), "/mo", 0).?);
    try std.testing.expectEqualStrings("start a fresh conversation while keeping managed processes", nthSlashCompletionDescription(testSlashRegistry(), "/cl", 0).?);
    try std.testing.expectEqualStrings("undo the latest tracked file operation", nthSlashCompletionDescription(testSlashRegistry(), "/un", 0).?);
    try std.testing.expectEqualStrings("open the fx feedback form", nthSlashCompletionDescription(testSlashRegistry(), "/fee", 0).?);
    try std.testing.expectEqualStrings("copy a private diagnostic trace as JSONL", nthSlashCompletionDescription(testSlashRegistry(), "/tr", 0).?);
    try std.testing.expectEqualStrings("summarize context into a fresh window", nthSlashCompletionDescription(testSlashRegistry(), "/comp", 0).?);
    try std.testing.expectEqualStrings("toggle Fast mode when supported", nthSlashCompletionDescription(testSlashRegistry(), "/fa", 0).?);
}

test "slash completion aliases participate in ranked order" {
    try std.testing.expectEqualStrings("/balance", firstSlashCompletion(testSlashRegistry(), "/ba").?);
    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(testSlashRegistry(), "/ba"));
    try std.testing.expectEqualStrings("/balance", nthSlashCompletion(testSlashRegistry(), "/ba", 0).?);
    try std.testing.expectEqualStrings("/feedback", nthSlashCompletion(testSlashRegistry(), "/ba", 1).?);
    try std.testing.expectEqualStrings("/balance", firstSlashCompletion(testSlashRegistry(), "/bal").?);
}

test "rendered slash welcome excludes non-welcome help entries" {
    const welcome_text = try renderSlashWelcome(std.testing.allocator, testSlashRegistry());
    defer std.testing.allocator.free(welcome_text);

    try std.testing.expect(std.mem.find(u8, welcome_text, "/image") == null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/help") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/clear") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/new") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/status") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/background") == null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/pr") == null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/issue") == null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/permissions") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/allowlist") != null);
    try std.testing.expect(std.mem.find(u8, welcome_text, "/quit") != null);
}

test "top-level help renders every visible command token" {
    const registry = testTopLevelRegistry();
    const text = try testTopLevelHelpText(std.testing.allocator);
    defer std.testing.allocator.free(text);

    for (registry.specs) |spec| {
        if (spec.hidden_from_top_level_help) continue;
        try std.testing.expect(topLevelHelpContainsCommandToken(text, spec.token.slice(registry.blob)));
    }
    var notes: PackedLineIter = .{ .bytes = registry.notes.slice(registry.helpBlob()) };
    while (notes.next()) |note| {
        try std.testing.expect(std.mem.find(u8, text, note) != null);
    }
}

test "top-level help lines fit representative terminal widths" {
    const registry = testTopLevelRegistry();
    const widths = [_]usize{ 60, 80, 120 };
    for (widths) |width| {
        const text = try renderTopLevelHelp(std.testing.allocator, registry, width, "9.8.7");
        defer std.testing.allocator.free(text);
        try expectAllLinesFit(text, width);
    }
}

const slack_options = [_]OptionDoc{.{ .flag = "--json", .description = "Emit installation metadata without credentials" }};
pub const packed_slack_options = packOptions(&slack_options);

pub const slack_install_spec: TopLevelSpec = .{
    .kind = .slack,
    .token = "slack",
    .usage = "slack <install|status|refresh> [--json]",
    .summary = "Install and manage the workspace Slack bot locally",
    .subcommands = &.{
        .{ .usage = "install", .description = "Authorize the bot through fx.sh and save its credentials", .options = &slack_options },
        .{ .usage = "status", .description = "Show the local installation", .options = &slack_options },
        .{ .usage = "refresh", .description = "Renew the bot's tokens without the browser", .options = &slack_options },
    },
    .options = &slack_options,
    .details = &.{
        "install opens Slack authorization through fx.sh and saves the bot credentials on this computer.",
        "status shows local installation metadata; refresh renews tokens without browser authorization.",
        "This is a workspace bot installer. Employee MCP login remains fx mcp login NAME.",
        "Credentials are saved in ~/.fx/slack/installation.json with owner-only permissions.",
        "Refresh runs only when requested; no background service is installed.",
    },
};

test "app argument completions route each command to its own group" {
    const mcp = [_]ArgumentCompletion{ .{ .full = "/mcp list" }, .{ .full = "/mcp show" } };
    const launch = [_]ArgumentCompletion{
        .{ .full = "/launch main", .description = "gpt-5", .select_description = true },
        .{ .full = "/launch scout", .description = "haiku 4-5", .select_description = true },
    };
    var registry: SlashRegistry = .{};
    registry.argument_groups = .{ &mcp, &launch, &.{} };

    try std.testing.expectEqual(@as(usize, 2), slashCompletionCount(registry, "/launch "));
    try std.testing.expectEqualStrings("main", nthSlashCompletionLabel(registry, "/launch ", 0).?);
    try std.testing.expectEqualStrings("gpt-5", nthSlashCompletionDescription(registry, "/launch ", 0).?);
    try std.testing.expect(nthSlashCompletionSelectsDescription(registry, "/launch ", 0));
    try std.testing.expectEqual(@as(usize, 1), slashCompletionCount(registry, "/launch sc"));
    try std.testing.expectEqualStrings("/launch scout", nthSlashCompletion(registry, "/launch sc", 0).?);

    try std.testing.expectEqualStrings("/mcp show", nthSlashCompletion(registry, "/mcp sh", 0).?);
    try std.testing.expect(!nthSlashCompletionSelectsDescription(registry, "/mcp ", 0));
    // A command without a group, or without its space, completes nothing from the app.
    try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(registry, "/launchx "));
}

test "/mcp runtime argument completion stops on any leading-dash token" {
    const mcp = [_]ArgumentCompletion{
        .{ .full = "/mcp approve --all" },
        .{ .full = "/mcp approve all" },
        .{ .full = "/mcp approve ops--all" },
        .{ .full = "/mcp approve my--srv" },
        .{ .full = "/mcp approve helper" },
        .{ .full = "/mcp reject all" },
        .{ .full = "/mcp reject ops--all" },
        .{ .full = "/mcp remove global" },
        .{ .full = "/mcp remove ops--all" },
        .{ .full = "/mcp login browser" },
        .{ .full = "/mcp login ops--all" },
        .{ .full = "/mcp logout all" },
        .{ .full = "/mcp show helper" },
    };
    var registry = testSlashRegistry();
    registry.argument_groups = .{ &mcp, &.{}, &.{} };

    const verbs = [_][]const u8{ "approve", "reject", "remove", "login", "logout", "show" };
    const option_queries = [_][]const u8{
        "-- --all",
        "-- -h",
        "-- --no-browser",
        "-- --global",
        "  -- --all",
        "--",
        "-- ",
        "-",
        "-h",
        "--help",
        "--all",
        "--global",
        "'--' --all",
        "'--' '--all'",
        "\"--\" \"--all\"",
        "'--all'",
        "\"--all\"",
        "\\--all",
        "all -h",
    };
    var buf: [128]u8 = undefined;
    for (verbs) |verb| {
        for (option_queries) |q| {
            const input = try std.mem.print(&buf, "/mcp {s} {s}", .{ verb, q });
            try std.testing.expectEqual(@as(usize, 0), slashCompletionCount(registry, input));
            try std.testing.expectEqualStrings(input, resolveSlashSubmission(registry, input, 0));
        }
    }
    try std.testing.expect(slashCompletionCount(registry, "/mcp approve al") > 0);
    try std.testing.expectEqualStrings("/mcp approve my--srv", nthSlashCompletion(registry, "/mcp approve my--srv", 0).?);
}

test "/mcp runtime argument completion returns no match for seeded queries with any leading-dash token" {
    const mcp = [_]ArgumentCompletion{
        .{ .full = "/mcp approve --all" },
        .{ .full = "/mcp approve all" },
        .{ .full = "/mcp approve ops--all" },
        .{ .full = "/mcp approve my--srv" },
        .{ .full = "/mcp approve helper" },
        .{ .full = "/mcp reject all" },
        .{ .full = "/mcp remove global" },
        .{ .full = "/mcp login browser" },
        .{ .full = "/mcp logout all" },
        .{ .full = "/mcp show helper" },
    };
    var registry = testSlashRegistry();
    registry.argument_groups = .{ &mcp, &.{}, &.{} };

    const verbs = [_][]const u8{ "approve", "reject", "remove", "login", "logout", "show" };
    const alphabet = "- \t\r\nabcdefghijlmnoprstuvwxy'\"\\012";
    const injected = [_][]const u8{ "-", "--", "-h", "--help", "--all", "--global", "--no-browser" };

    var prng = std.Random.DefaultPrng.init(0x5eed4b19);
    const rng = prng.random();
    var option_hits: usize = 0;
    var query_buf: [64]u8 = undefined;
    var input_buf: [96]u8 = undefined;

    for (0..500) |i| {
        const len = rng.intRangeAtMost(usize, 0, 32);
        for (0..len) |j| query_buf[j] = alphabet[rng.uintLessThan(usize, alphabet.len)];
        var qlen = len;
        if (i % 2 == 1) {
            const tok = injected[rng.uintLessThan(usize, injected.len)];
            if (qlen > 0) {
                query_buf[qlen] = ' ';
                qlen += 1;
            }
            @memcpy(query_buf[qlen .. qlen + tok.len], tok);
            qlen += tok.len;
        }
        const arg_query = query_buf[0..qlen];
        var expected_option = false;
        var it = std.mem.tokenizeAny(u8, arg_query, " \t\r\n");
        while (it.next()) |tok| {
            const first = std.mem.trimStart(u8, tok, "'\"\\");
            if (first.len > 0 and first[0] == '-') {
                expected_option = true;
                break;
            }
        }
        const verb = verbs[rng.uintLessThan(usize, verbs.len)];
        const input = try std.mem.print(&input_buf, "/mcp {s} {s}", .{ verb, arg_query });
        const count = slashCompletionCount(registry, input);
        try std.testing.expect(count <= mcp.len);
        if (expected_option) {
            option_hits += 1;
            try std.testing.expectEqual(@as(usize, 0), count);
            try std.testing.expect(nthSlashCompletion(registry, input, 0) == null);
            try std.testing.expectEqualStrings(input, resolveSlashSubmission(registry, input, 0));
        }
    }
    try std.testing.expect(option_hits >= 250);
}

fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .@"struct" => |info| inline for (info.field_types) |field_type| {
            if (typeContainsPointer(field_type)) break true;
        } else false,
        .array => |arr| typeContainsPointer(arr.child),
        else => false,
    };
}

test "command registries store pointer-free packed entries" {
    const SlashElem = @typeInfo(@FieldType(SlashRegistry, "commands")).pointer.child;
    const TopLevelElem = @typeInfo(@FieldType(TopLevelRegistry, "specs")).pointer.child;
    try std.testing.expect(!typeContainsPointer(SlashElem));
    try std.testing.expect(!typeContainsPointer(TopLevelElem));
    try std.testing.expect(!typeContainsPointer(PackedOption));
    try std.testing.expect(!typeContainsPointer(PackedSubcommand));
    try std.testing.expect(!typeContainsPointer(PackedHelpEntry));
    try std.testing.expect(!typeContainsPointer(PackedHelpGroup));
    try std.testing.expect(!typeContainsPointer(PackedFlag));
    try std.testing.expect(!typeContainsPointer(PackedExample));
    try std.testing.expect(!typeContainsPointer(PackedResource));
}
