const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const max_frontmatter_bytes: usize = 64 * 1024;
pub const max_name_bytes: usize = 256;

/// Returns the nonempty input unchanged, or the static main-document path.
pub fn resource_path_or_main(resource: ?[]const u8) []const u8 {
    const path = resource orelse return "SKILL.md";
    return if (path.len == 0) "SKILL.md" else path;
}

test "skill resource defaulting preserves explicit paths" {
    const cases = [_]struct { input: ?[]const u8, expected: []const u8 }{
        .{ .input = null, .expected = "SKILL.md" },
        .{ .input = "", .expected = "SKILL.md" },
        .{ .input = "SKILL.md", .expected = "SKILL.md" },
        .{ .input = "references/rules.md", .expected = "references/rules.md" },
        .{ .input = " ", .expected = " " },
        .{ .input = "../outside", .expected = "../outside" },
    };
    for (cases) |case| {
        const path = resource_path_or_main(case.input);
        try std.testing.expectEqualStrings(case.expected, path);
        try std.testing.expectEqualStrings(path, resource_path_or_main(path));
        if (case.input) |input| if (input.len > 0) {
            try std.testing.expectEqual(input.ptr, path.ptr);
        };
    }
}

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    source: SkillSource,
    /// Owned with discovered entries. Null keeps managed skills strict.
    read_authority: ?[]const u8 = null,
    /// Owned with discovered entries when the skill's root directory itself
    /// may traverse a symlink inside an authority (for example `~/.fx/skills`
    /// symlinked inside `$HOME` while candidate symlinks stay `link_not_followed`).
    root_read_authority: ?[]const u8 = null,
    metadata_inode: std.Io.File.INode = 0,
    metadata_size: u64 = 0,
    metadata_mtime: std.Io.Timestamp = .zero,
};

pub const SkillDiagnosticCause = union(enum) {
    invalid_metadata: InvalidMetadataCause,
    linked_candidate_unavailable,
    /// A link in a root that follows no links, such as fx's own skills folder.
    link_not_followed,
    unreadable,
    oversized,
};

pub const SkillDiagnosticScope = enum { root, candidate };

pub const SkillDiagnostic = struct {
    path: []const u8,
    source: SkillSource,
    scope: SkillDiagnosticScope,
    cause: SkillDiagnosticCause,
    /// Optional static reason string (for example "permission denied"); borrowed, never owned.
    reason: ?[]const u8 = null,
};

pub const PreparedSkill = struct {
    skill: Skill,
    diagnostics: []SkillDiagnostic = &.{},
};

pub const ExecuteOutput = struct {
    model_output: []const u8,
    notice: ?[]const u8 = null,
    diagnostic_notice: ?[]const u8 = null,
    complete: bool = false,
};

/// Both variants own their slices in the preparation allocator.
pub const CallPreparation = union(enum) {
    selected: PreparedSkill,
    failure: ExecuteOutput,
};

/// Borrows roots from the catalog retained by the active turn.
pub const Locations = struct {
    namespace: u64 = 0,
    roots: []const []const u8 = &.{},
    skills: []const Skill = &.{},
    diagnostics: []const SkillDiagnostic = &.{},

    /// The location the skill catalog gives the skill at `skill_path`, which
    /// `resolve` maps back to it. Null when its directory is not one of the
    /// roots.
    pub fn locationOf(self: Locations, alloc: std.mem.Allocator, skill_path: []const u8) !?[]u8 {
        const parent = std.Io.Dir.path.dirname(skill_path) orelse return null;
        const index = for (self.roots, 0..) |root, index| {
            if (std.mem.eql(u8, root, parent)) break index;
        } else return null;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        out.writer.print("skill:{x:0>16}:{d}/", .{ self.namespace, index }) catch return error.OutOfMemory;
        (std.Uri.Component{ .raw = std.Io.Dir.path.basename(skill_path) }).formatEscaped(&out.writer) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    pub fn resolveByName(self: Locations, name: []const u8) SkillNameResolution {
        return resolveSkillByName(self.skills, name, false);
    }

    pub fn resolve(self: Locations, alloc: std.mem.Allocator, location: []const u8) ![]u8 {
        if (!std.mem.startsWith(u8, location, "skill:")) return alloc.dupe(u8, location);
        const suffix = location["skill:".len..];
        if (suffix.len < 19 or suffix[16] != ':') return error.InvalidSkillLocation;
        const namespace = std.fmt.parseInt(u64, suffix[0..16], 16) catch return error.InvalidSkillLocation;
        if (namespace != self.namespace) return error.StaleSkillLocation;
        const slash = std.mem.findScalar(u8, suffix[17..], '/') orelse return error.InvalidSkillLocation;
        const index = std.fmt.parseInt(usize, suffix[17..][0..slash], 10) catch return error.InvalidSkillLocation;
        if (index >= self.roots.len) return error.InvalidSkillLocation;
        const encoded_leaf = suffix[17 + slash + 1 ..];
        var position: usize = 0;
        while (position < encoded_leaf.len) : (position += 1) {
            if (encoded_leaf[position] != '%') continue;
            if (encoded_leaf.len - position < 3 or !std.ascii.isHex(encoded_leaf[position + 1]) or !std.ascii.isHex(encoded_leaf[position + 2])) return error.InvalidSkillLocation;
            position += 2;
        }
        const decoded = try alloc.dupe(u8, encoded_leaf);
        defer alloc.free(decoded);
        const leaf = std.Uri.percentDecodeInPlace(decoded);
        if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..") or
            std.mem.findAny(u8, leaf, "/\\\x00") != null or !std.unicode.utf8ValidateSlice(leaf)) return error.InvalidSkillLocation;
        return std.Io.Dir.path.join(alloc, &.{ self.roots[index], leaf });
    }
};

pub const SkillSource = enum {
    workspace_fx,
    workspace_agents,
    global_fx,
    global_agents,
};

const SkillNameResolution = union(enum) { found: usize, not_found, ambiguous_name };

fn sourceRank(source: SkillSource) u8 {
    return switch (source) {
        .global_fx => 0,
        .global_agents => 1,
        .workspace_fx, .workspace_agents => 2,
    };
}

fn workspaceBase(skill: Skill) ?[]const u8 {
    if (skill.read_authority) |base| return base;
    const path = std.Io.Dir.path;
    const root = path.dirname(skill.path) orelse return null;
    if (!std.mem.eql(u8, path.basename(root), "skills")) return null;
    const dot = path.dirname(root) orelse return null;
    const expected = if (skill.source == .workspace_fx) ".fx" else ".agents";
    return if (std.mem.eql(u8, path.basename(dot), expected)) path.dirname(dot) else null;
}

pub fn resolveSkillByName(skills: []const Skill, name: []const u8, ignore_case: bool) SkillNameResolution {
    var best_index: ?usize = null;
    var best_rank: u8 = 3;
    var ambiguous = false;
    var multi_folder = false;
    for (skills, 0..) |skill, index| {
        if (!(if (ignore_case) std.ascii.eqlIgnoreCase(skill.name, name) else std.mem.eql(u8, skill.name, name))) continue;
        const rank = sourceRank(skill.source);
        if (rank < best_rank) {
            best_index = index;
            best_rank = rank;
            ambiguous = false;
        } else if (rank == best_rank and rank < 2) {
            ambiguous = true;
        } else if (rank == best_rank) {
            const prev = skills[best_index.?];
            const a = workspaceBase(prev);
            const b = workspaceBase(skill);
            if (a == null or b == null or !std.mem.eql(u8, a.?, b.?)) {
                multi_folder = true;
                ambiguous = true;
            } else if (skill.source == .workspace_fx and prev.source == .workspace_agents) {
                best_index = index;
                ambiguous = multi_folder;
            } else if (skill.source == prev.source) ambiguous = true;
        }
    }
    if (ambiguous) return .ambiguous_name;
    return if (best_index) |index| .{ .found = index } else .not_found;
}

test "a skill's location resolves back to its path" {
    const alloc = std.testing.allocator;
    const locations: Locations = .{ .namespace = 19, .roots = &.{ "/first", "/second" } };
    const location = (try locations.locationOf(alloc, "/second/review notes")).?;
    defer alloc.free(location);
    try std.testing.expectEqualStrings("skill:0000000000000013:1/review%20notes", location);
    const path = try locations.resolve(alloc, location);
    defer alloc.free(path);
    try std.testing.expectEqualStrings("/second/review notes", path);
    try std.testing.expectEqual(@as(?[]u8, null), try locations.locationOf(alloc, "/elsewhere/review"));
}

test "skill locations preserve exact roots and reject stale namespaces" {
    const alloc = std.testing.allocator;
    const locations: Locations = .{ .namespace = 19, .roots = &.{ "/first", "/second" } };
    const exact = try locations.resolve(alloc, "skill:0000000000000013:1/review");
    defer alloc.free(exact);
    try std.testing.expectEqualStrings("/second/review", exact);
    try std.testing.expectError(error.StaleSkillLocation, locations.resolve(alloc, "skill:0000000000000012:1/review"));
    try std.testing.expectError(error.InvalidSkillLocation, locations.resolve(alloc, "skill:0000000000000013:2/review"));
    try std.testing.expectError(error.InvalidSkillLocation, locations.resolve(alloc, "skill:0000000000000013:0/../review"));
    try std.testing.expectError(error.InvalidSkillLocation, locations.resolve(alloc, "skill:0000000000000013:0/.."));
}

test "skill locations decode escaped path characters without permitting traversal" {
    const alloc = std.testing.allocator;
    const locations: Locations = .{ .namespace = 1, .roots = &.{"/root"} };
    const path = try locations.resolve(alloc, "skill:0000000000000001:0/review%26more");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("/root/review&more", path);
    try std.testing.expectError(error.InvalidSkillLocation, locations.resolve(alloc, "skill:0000000000000001:0/%2e%2e"));
    try std.testing.expectError(error.InvalidSkillLocation, locations.resolve(alloc, "skill:0000000000000001:0/review%2fother"));
}

/// One default skill root. `path` is relative to a workspace ancestor or the
/// home directory, depending on which table declares the spec.
pub const RootSpec = struct {
    source: SkillSource,
    path: []const u8,
};

/// Borrowed root policy supplied by a product capability owner.
pub const RootPolicy = struct {
    workspace_roots: []const RootSpec = &.{},
    /// Source identity for the managed install directory passed to discovery.
    /// A null source excludes that directory from the policy.
    managed_root_source: ?SkillSource,
    global_roots: []const RootSpec = &.{},
};

pub const InvalidMetadataCause = enum {
    frontmatter_too_long,
    missing_closing_delimiter,
    missing_name,
    duplicate_recognized_key,
    invalid_name,
    name_too_long,
    malformed_quote,
    unsupported_multiline,
    invalid_utf8,
    control_byte,
};

const MetadataStatus = union(enum) {
    no_frontmatter,
    valid,
    invalid: InvalidMetadataCause,
};

const BlockDescriptionStyle = enum {
    folded_clip,
    folded_strip,
    literal_clip,
    plain_folded,
};

const BlockDescription = struct {
    style: BlockDescriptionStyle,
    base_indent: usize,
    decoded_len: usize,

    fn decode_into(self: BlockDescription, raw: []const u8, output: []u8) void {
        std.debug.assert(output.len == self.decoded_len);
        const written = if (self.style == .plain_folded)
            decode_plain_description(raw, output)
        else
            decode_block_description(raw, self.base_indent, self.style, output);
        std.debug.assert(written == output.len);
    }
};

const ParsedSkillFile = struct {
    name: ?[]const u8,
    description: ?[]const u8,
    description_block: ?BlockDescription = null,
    body: []const u8,
    status: MetadataStatus,
};

pub const SkillMetadata = struct {
    name: []const u8,
    description: []const u8,
    description_block: ?BlockDescription,

    pub fn description_len(self: SkillMetadata) usize {
        return if (self.description_block) |block| block.decoded_len else self.description.len;
    }

    pub fn write_description(self: SkillMetadata, output: []u8) void {
        std.debug.assert(output.len == self.description_len());
        if (self.description_block) |block| {
            block.decode_into(self.description, output);
        } else {
            @memcpy(output, self.description);
        }
    }
};

const SkillMetadataResult = union(enum) {
    valid: SkillMetadata,
    invalid: InvalidMetadataCause,
};

pub fn resolveMetadata(parsed: ParsedSkillFile, fallback_name: []const u8) SkillMetadataResult {
    return switch (parsed.status) {
        .no_frontmatter => if (invalidSkillNameCause(fallback_name)) |cause|
            .{ .invalid = cause }
        else
            .{ .valid = .{ .name = fallback_name, .description = "", .description_block = null } },
        .valid => .{ .valid = .{
            .name = parsed.name.?,
            .description = parsed.description orelse "",
            .description_block = parsed.description_block,
        } },
        .invalid => |cause| .{ .invalid = cause },
    };
}

pub fn parseSkillFile(content: []const u8) ParsedSkillFile {
    const header_start = frontmatterHeaderStart(content) orelse {
        return .{
            .name = null,
            .description = null,
            .body = content,
            .status = .no_frontmatter,
        };
    };
    const closing = findClosingDelimiter(content[0..@min(content.len, max_frontmatter_bytes + 1)], header_start) orelse {
        return .{
            .name = null,
            .description = null,
            .body = content,
            .status = .{ .invalid = if (content.len > max_frontmatter_bytes) .frontmatter_too_long else .missing_closing_delimiter },
        };
    };
    if (closing.body_start > max_frontmatter_bytes) return .{
        .name = null,
        .description = null,
        .body = content,
        .status = .{ .invalid = .frontmatter_too_long },
    };

    const header = content[header_start..closing.header_end];
    const body = std.mem.trimStart(u8, content[closing.body_start..], "\r\n");

    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var description_block: ?BlockDescription = null;
    var invalid_cause: ?InvalidMetadataCause = null;
    var saw_name = false;
    var saw_description = false;
    var previous_line_recognized = false;

    var line_offset: usize = 0;
    while (headerLineAt(header, line_offset)) |line| {
        line_offset = line.next;
        const trimmed = std.mem.trim(u8, line.bytes, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        // Recognized keys live only at the top level. An indented line continues
        // the previous key's value, so a `name` or `description` nested under a
        // map such as `metadata:` belongs to that map, not to the skill.
        if (line.bytes[0] == ' ' or line.bytes[0] == '\t') {
            if (previous_line_recognized) setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
            previous_line_recognized = false;
            continue;
        }

        const colon_idx = std.mem.find(u8, trimmed, ":") orelse {
            previous_line_recognized = false;
            continue;
        };
        const key = std.mem.trim(u8, trimmed[0..colon_idx], " \t");
        const raw_value = std.mem.trim(u8, trimmed[colon_idx + 1 ..], " \t");

        if (std.mem.eql(u8, key, "name")) {
            previous_line_recognized = true;
            if (saw_name) setFirstInvalidCause(&invalid_cause, .duplicate_recognized_key);
            saw_name = true;
            const parsed_value = parseRecognizedValue(raw_value);
            name = parsed_value.value;
            if (parsed_value.invalid_cause) |cause| setFirstInvalidCause(&invalid_cause, cause);
        } else if (std.mem.eql(u8, key, "description")) {
            if (saw_description) setFirstInvalidCause(&invalid_cause, .duplicate_recognized_key);
            saw_description = true;
            if (block_description_style(raw_value)) |style| {
                const parsed_block = parse_block_description(header, line_offset, style);
                description = parsed_block.value;
                description_block = parsed_block.block;
                line_offset = parsed_block.next_offset;
                previous_line_recognized = false;
                if (parsed_block.invalid_cause) |cause| setFirstInvalidCause(&invalid_cause, cause);
            } else if (parse_plain_description(header, line, raw_value)) |parsed_plain| {
                description = parsed_plain.value;
                description_block = parsed_plain.block;
                line_offset = parsed_plain.next_offset;
                previous_line_recognized = false;
                if (parsed_plain.invalid_cause) |cause| setFirstInvalidCause(&invalid_cause, cause);
            } else {
                previous_line_recognized = true;
                const parsed_value = parseRecognizedValue(raw_value);
                description = parsed_value.value;
                description_block = null;
                if (parsed_value.invalid_cause) |cause| setFirstInvalidCause(&invalid_cause, cause);
            }
        } else {
            previous_line_recognized = false;
        }
    }

    if (name) |skill_name| {
        if (invalidSkillNameCause(skill_name)) |cause| setFirstInvalidCause(&invalid_cause, cause);
    } else {
        setFirstInvalidCause(&invalid_cause, .missing_name);
    }
    if (description_block == null) {
        if (description) |skill_description| {
            if (invalidTextCause(skill_description)) |cause| {
                setFirstInvalidCause(&invalid_cause, cause);
            }
        }
    }
    if (invalid_cause != null) description_block = null;

    return .{
        .name = name,
        .description = description,
        .description_block = description_block,
        .body = body,
        .status = if (invalid_cause) |cause| .{ .invalid = cause } else .valid,
    };
}

const HeaderLine = struct {
    start: usize,
    bytes: []const u8,
    next: usize,
};

fn headerLineAt(header: []const u8, start: usize) ?HeaderLine {
    if (start >= header.len) return null;
    const newline_offset = std.mem.findScalar(u8, header[start..], '\n');
    const line_end = if (newline_offset) |offset| start + offset else header.len;
    const raw_line = header[start..line_end];
    const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
        raw_line[0 .. raw_line.len - 1]
    else
        raw_line;
    return .{
        .start = start,
        .bytes = line,
        .next = if (newline_offset != null) line_end + 1 else line_end,
    };
}

const ParsedBlockDescription = struct {
    value: []const u8,
    block: BlockDescription,
    next_offset: usize,
    invalid_cause: ?InvalidMetadataCause,
};

fn parse_block_description(header: []const u8, start: usize, style: BlockDescriptionStyle) ParsedBlockDescription {
    var base_indent: ?usize = null;
    var invalid_cause: ?InvalidMetadataCause = null;
    var can_decode = true;
    var line_offset = start;
    var block_end = header.len;

    while (headerLineAt(header, line_offset)) |line| {
        line_offset = line.next;
        if (is_structural_blank(line.bytes)) continue;

        const indent = leading_space_count(line.bytes);
        if (indent == 0) {
            if (line.bytes[0] == '\t') {
                setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
                can_decode = false;
                continue;
            }
            block_end = line.start;
            line_offset = line.start;
            break;
        }
        if (indent < line.bytes.len and line.bytes[indent] == '\t') {
            setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
            can_decode = false;
            continue;
        }

        if (base_indent) |established_indent| {
            if (indent < established_indent) {
                setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
                can_decode = false;
                continue;
            }
        } else {
            base_indent = indent;
        }

        const content_line = line.bytes[base_indent.?..];
        if (invalidTextCause(content_line)) |cause| setFirstInvalidCause(&invalid_cause, cause);
    }

    const raw_value = header[start..block_end];
    const decoded_len = if (can_decode)
        decode_block_description(raw_value, base_indent orelse 0, style, null)
    else
        0;

    return .{
        .value = raw_value,
        .block = .{
            .style = style,
            .base_indent = base_indent orelse 0,
            .decoded_len = decoded_len,
        },
        .next_offset = line_offset,
        .invalid_cause = invalid_cause,
    };
}

// Plain scalars fold continuation lines without the trailing newline of a block.
// Keep the original slice borrowed so discovery and invocation use the same decoder.
fn parse_plain_description(header: []const u8, first: HeaderLine, initial: []const u8) ?ParsedBlockDescription {
    const key_indent = leading_space_count(first.bytes);
    if (key_indent != 0 or first.bytes[0] == '\t') return null;
    var offset = first.next;
    while (headerLineAt(header, offset)) |line| {
        offset = line.next;
        if (is_structural_blank(line.bytes)) continue;
        const indent = leading_space_count(line.bytes);
        if (line.bytes[indent] == '#') continue;
        if (indent <= key_indent) return null;
        break;
    } else return null;

    var invalid_cause: ?InvalidMetadataCause = null;
    var ended_by_comment = false;
    var has_content = false;
    validate_plain_line(initial, &has_content, &ended_by_comment, &invalid_cause);
    offset = first.next;
    while (headerLineAt(header, offset)) |line| {
        if (is_structural_blank(line.bytes)) {
            offset = line.next;
            continue;
        }
        const indent = leading_space_count(line.bytes);
        if (line.bytes[indent] == '#') {
            offset = line.next;
            validate_plain_line(line.bytes[indent..], &has_content, &ended_by_comment, &invalid_cause);
            continue;
        }
        if (indent <= key_indent) {
            if (line.bytes[indent] != '\t') {
                if (std.mem.findScalar(u8, line.bytes, ':') == null) {
                    setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
                }
                break;
            }
            setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
            offset = line.next;
            continue;
        }
        offset = line.next;
        const value = std.mem.trim(u8, line.bytes[indent..], " \t");
        if (ended_by_comment and value.len > 0 and value[0] != '#') {
            setFirstInvalidCause(&invalid_cause, .unsupported_multiline);
        }
        validate_plain_line(value, &has_content, &ended_by_comment, &invalid_cause);
    }
    const raw = header[first.start..offset];
    return .{
        .value = raw,
        .block = .{ .style = .plain_folded, .base_indent = 0, .decoded_len = decode_plain_description(raw, null) },
        .next_offset = offset,
        .invalid_cause = invalid_cause,
    };
}

fn plain_content(value: []const u8) []const u8 {
    for (value, 0..) |byte, index| {
        if (byte == '#' and (index == 0 or value[index - 1] == ' ' or value[index - 1] == '\t')) {
            return std.mem.trimEnd(u8, value[0..index], " \t");
        }
    }
    return value;
}

fn validate_plain_line(value: []const u8, has_content: *bool, ended_by_comment: *bool, invalid_cause: *?InvalidMetadataCause) void {
    const content = plain_content(value);
    if (invalidTextCause(content)) |cause| setFirstInvalidCause(invalid_cause, cause);
    if (content.len != value.len and (has_content.* or content.len > 0)) ended_by_comment.* = true;
    if (content.len == 0) return;
    if (!has_content.* and (std.mem.findScalar(u8, "[]{} ,&*!|>'\"%@`", content[0]) != null or
        ((content[0] == '-' or content[0] == '?' or content[0] == ':') and
            (content.len == 1 or content[1] == ' ' or content[1] == '\t'))))
    {
        setFirstInvalidCause(invalid_cause, .unsupported_multiline);
    }
    has_content.* = true;
    for (content, 0..) |byte, index| {
        if (byte == ':' and (index + 1 == content.len or content[index + 1] == ' ' or content[index + 1] == '\t')) {
            setFirstInvalidCause(invalid_cause, .unsupported_multiline);
        }
    }
}

fn decode_plain_description(raw: []const u8, output: ?[]u8) usize {
    var emitter: DescriptionEmitter = .{ .output = output };
    var offset: usize = 0;
    var first = true;
    var has_content = false;
    var blank_lines: usize = 0;
    while (headerLineAt(raw, offset)) |line| {
        offset = line.next;
        const text = if (first) first: {
            first = false;
            const colon = std.mem.findScalar(u8, line.bytes, ':').?;
            break :first line.bytes[colon + 1 ..];
        } else line.bytes;
        const trimmed = std.mem.trim(u8, text, " \t");
        const content = plain_content(trimmed);
        if (content.len == 0) {
            if (has_content and trimmed.len == 0) blank_lines += 1;
            continue;
        }
        if (has_content) {
            if (blank_lines == 0) {
                emitter.write(" ");
            } else {
                for (0..blank_lines) |_| emitter.write("\n");
            }
        }
        emitter.write(content);
        has_content = true;
        blank_lines = 0;
    }
    return emitter.len;
}

fn block_description_style(value: []const u8) ?BlockDescriptionStyle {
    if (std.mem.eql(u8, value, ">")) return .folded_clip;
    if (std.mem.eql(u8, value, ">-")) return .folded_strip;
    if (std.mem.eql(u8, value, "|")) return .literal_clip;
    return null;
}

fn is_structural_blank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn leading_space_count(line: []const u8) usize {
    var count: usize = 0;
    while (count < line.len and line[count] == ' ') : (count += 1) {}
    return count;
}

const DescriptionEmitter = struct {
    output: ?[]u8,
    len: usize = 0,

    fn write(self: *DescriptionEmitter, value: []const u8) void {
        const end = std.math.add(usize, self.len, value.len) catch std.math.maxInt(usize);
        if (self.output) |output| {
            std.debug.assert(end <= output.len);
            @memcpy(output[self.len..end], value);
        }
        self.len = end;
    }
};

fn decode_block_description(
    raw: []const u8,
    base_indent: usize,
    style: BlockDescriptionStyle,
    output: ?[]u8,
) usize {
    var last_nonblank_next: usize = 0;
    var line_offset: usize = 0;
    while (headerLineAt(raw, line_offset)) |line| {
        line_offset = line.next;
        if (!is_structural_blank(line.bytes)) last_nonblank_next = line.next;
    }
    if (last_nonblank_next == 0) return 0;

    var emitter: DescriptionEmitter = .{ .output = output };
    var previous_nonblank = false;
    var first = true;
    line_offset = 0;
    while (line_offset < last_nonblank_next) {
        const line = headerLineAt(raw, line_offset) orelse break;
        line_offset = line.next;
        const nonblank = !is_structural_blank(line.bytes);
        if (!first) {
            const separator = switch (style) {
                .literal_clip => "\n",
                .folded_clip, .folded_strip => if (previous_nonblank and nonblank) " " else "\n",
                .plain_folded => unreachable,
            };
            emitter.write(separator);
        }
        if (nonblank) emitter.write(line.bytes[base_indent..]);
        previous_nonblank = nonblank;
        first = false;
    }
    switch (style) {
        .folded_clip, .literal_clip => emitter.write("\n"),
        .folded_strip => {},
        .plain_folded => unreachable,
    }
    return emitter.len;
}

const ClosingDelimiter = struct {
    header_end: usize,
    body_start: usize,
};

fn frontmatterHeaderStart(content: []const u8) ?usize {
    if (std.mem.startsWith(u8, content, "---\r\n")) return 5;
    if (std.mem.startsWith(u8, content, "---\n")) return 4;
    if (std.mem.eql(u8, content, "---")) return 3;
    return null;
}

const SkillMetadataScanner = struct {
    offset: usize,
    line_prefix: [4]u8 = undefined,
    line_len: usize = 0,

    fn init(header_start: usize) SkillMetadataScanner {
        return .{ .offset = header_start };
    }

    fn scan(self: *SkillMetadataScanner, content: []const u8, complete: bool) bool {
        while (self.offset < content.len) {
            const byte = content[self.offset];
            self.offset += 1;
            if (byte == '\n') {
                const closing = self.isClosingLine(true);
                self.line_len = 0;
                if (closing) return true;
                continue;
            }
            if (self.line_len < self.line_prefix.len) {
                self.line_prefix[self.line_len] = byte;
            }
            self.line_len += 1;
        }
        return complete and self.isClosingLine(false);
    }

    fn isClosingLine(self: SkillMetadataScanner, newline_terminated: bool) bool {
        if (self.line_len == 3 and std.mem.eql(u8, self.line_prefix[0..3], "---")) return true;
        return newline_terminated and
            self.line_len == 4 and
            std.mem.eql(u8, self.line_prefix[0..4], "---\r");
    }
};

pub fn readMetadataPrefix(alloc: std.mem.Allocator, file: *std.Io.File, file_size: usize) ![]u8 {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    var chunk: [16 * 1024]u8 = undefined;
    const readable_size = @min(file_size, max_frontmatter_bytes + 1);
    var scanner: ?SkillMetadataScanner = null;
    var metadata_complete = false;

    while (content.items.len < readable_size) {
        const wanted = @min(chunk.len, readable_size - content.items.len);
        const read = try file.readPositionalAll(io_mod.getIo(), chunk[0..wanted], content.items.len);
        if (read == 0) return error.UnexpectedEndOfFile;
        try content.appendSlice(alloc, chunk[0..read]);

        const file_complete = content.items.len == file_size;
        if (scanner == null) {
            if (content.items.len < 5 and !file_complete) continue;
            const header_start = frontmatterHeaderStart(content.items) orelse {
                metadata_complete = true;
                break;
            };
            scanner = SkillMetadataScanner.init(header_start);
        }
        if (scanner.?.scan(content.items, file_complete)) {
            metadata_complete = true;
            break;
        }
    }
    if (!metadata_complete and content.items.len < file_size) return error.StreamTooLong;
    return try content.toOwnedSlice(alloc);
}

fn findClosingDelimiter(content: []const u8, header_start: usize) ?ClosingDelimiter {
    var line_start = header_start;
    while (line_start <= content.len) {
        const newline_offset = std.mem.findScalar(u8, content[line_start..], '\n');
        const line_end = if (newline_offset) |offset| line_start + offset else content.len;
        const raw_line = content[line_start..line_end];
        const line = if (newline_offset != null and raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;

        if (std.mem.eql(u8, line, "---")) {
            return .{
                .header_end = line_start,
                .body_start = if (newline_offset != null) line_end + 1 else line_end,
            };
        }
        if (newline_offset == null) return null;
        line_start = line_end + 1;
    }
    return null;
}

const ParsedRecognizedValue = struct {
    value: []const u8,
    invalid_cause: ?InvalidMetadataCause = null,
};

fn parseRecognizedValue(value: []const u8) ParsedRecognizedValue {
    if (value.len > 0 and (value[0] == '|' or value[0] == '>')) {
        return .{ .value = value, .invalid_cause = .unsupported_multiline };
    }

    const starts_with_quote = value.len > 0 and (value[0] == '\'' or value[0] == '"');
    const ends_with_quote = value.len > 0 and (value[value.len - 1] == '\'' or value[value.len - 1] == '"');
    if (starts_with_quote or ends_with_quote) {
        if (value.len >= 2 and value[0] == value[value.len - 1]) {
            return .{ .value = value[1 .. value.len - 1] };
        }
        return .{ .value = value, .invalid_cause = .malformed_quote };
    }
    return .{ .value = value };
}

fn setFirstInvalidCause(current: *?InvalidMetadataCause, cause: InvalidMetadataCause) void {
    if (current.* == null) current.* = cause;
}

fn invalidTextCause(value: []const u8) ?InvalidMetadataCause {
    if (!std.unicode.utf8ValidateSlice(value)) return .invalid_utf8;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .control_byte;
    }
    return null;
}

fn invalidSkillNameCause(name: []const u8) ?InvalidMetadataCause {
    if (name.len == 0) return .missing_name;
    if (name.len > max_name_bytes) return .name_too_long;
    if (invalidTextCause(name)) |cause| return cause;
    validateManagedSkillName(name) catch return .invalid_name;
    return null;
}

pub fn validateManagedSkillName(name: []const u8) !void {
    if (name.len == 0 or name.len > max_name_bytes) return error.InvalidSkillName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidSkillName;
    if (std.Io.Dir.path.isAbsolute(name)) return error.InvalidSkillName;
    if (std.mem.findScalar(u8, name, '/') != null) return error.InvalidSkillName;
    if (std.mem.findScalar(u8, name, '\\') != null) return error.InvalidSkillName;
}

test "parseSkillFile with full frontmatter" {
    const content =
        \\---
        \\name: my-skill
        \\description: Helps with testing
        \\---
        \\
        \\# My Skill
        \\
        \\Do the thing.
    ;
    const parsed = parseSkillFile(content);
    try std.testing.expectEqualStrings("my-skill", parsed.name.?);
    try std.testing.expectEqualStrings("Helps with testing", parsed.description.?);
    try std.testing.expectEqualStrings("# My Skill\n\nDo the thing.", parsed.body);
}

test "parseSkillFile accepts supported description block forms" {
    const cases = [_][]const u8{
        "---\nname: folded\ndescription: >\n  Fold this\n  onto one line.\n---\nBody",
        "---\nname: folded-strip\ndescription: >-\n  Fold without\n  a trailing newline.\n---\nBody",
        "---\nname: literal\ndescription: |\n  Keep this\n  on two lines.\n---\nBody",
    };

    for (cases) |content| {
        const parsed = parseSkillFile(content);
        try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
    }
}

test "description blocks preserve folded literal and trailing newline semantics" {
    try expectResolvedDescription(
        "---\nname: folded\ndescription: >\n  Fold this\n  onto one line.\n\n  Keep this paragraph.\n---\nBody",
        "Fold this onto one line.\n\nKeep this paragraph.\n",
    );
    try expectResolvedDescription(
        "---\nname: folded-strip\ndescription: >-\n  Fold without\n  a trailing newline.\n---\nBody",
        "Fold without a trailing newline.",
    );
    try expectResolvedDescription(
        "---\nname: literal\ndescription: |\n  Keep this\n  on two lines.\n---\nBody",
        "Keep this\non two lines.\n",
    );
    try expectResolvedDescription(
        "---\r\nname: crlf\r\ndescription: |\r\n  first\r\n  second\r\n---\r\nBody",
        "first\nsecond\n",
    );
    try expectResolvedDescription(
        "---\nname: empty\ndescription: >\n\n---\nBody",
        "",
    );
}

test "description blocks return to top-level metadata and reject malformed structure" {
    const valid = parseSkillFile(
        "---\n" ++
            "description: >-\n" ++
            "  first\n" ++
            "    extra indent\n" ++
            "name: after-block\n" ++
            "---\nBody",
    );
    try std.testing.expectEqual(MetadataStatus.valid, valid.status);
    try std.testing.expectEqualStrings("after-block", valid.name.?);
    try expectResolvedDescription(
        "---\ndescription: >-\n  first\n    extra indent\nname: after-block\n---\nBody",
        "first   extra indent",
    );

    const Case = struct {
        content: []const u8,
        cause: InvalidMetadataCause,
    };
    const cases = [_]Case{
        .{
            .content = "---\nname: unsupported\ndescription: >+\n  value\n---\n",
            .cause = .unsupported_multiline,
        },
        .{
            .content = "---\nname: >\n  block names stay invalid\n---\n",
            .cause = .unsupported_multiline,
        },
        .{
            .content = "---\nname: tabbed\ndescription: >\n\tvalue\n---\n",
            .cause = .unsupported_multiline,
        },
        .{
            .content = "---\nname: shallow\ndescription: >\n   first\n  smaller indent\n---\n",
            .cause = .unsupported_multiline,
        },
        .{
            .content = "---\nname: invalid-utf8\ndescription: >\n  bad\xff\n---\n",
            .cause = .invalid_utf8,
        },
        .{
            .content = "---\nname: control\ndescription: >\n  bad\x01\n---\n",
            .cause = .control_byte,
        },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            MetadataStatus{ .invalid = case.cause },
            parseSkillFile(case.content).status,
        );
    }
}

test "skill metadata accepts descriptions within the frontmatter bound" {
    const description = text_utils.repeat("use this workflow for the specified task ", 160);
    const content = "---\nname: thorough\ndescription: " ++ description ++ "\n---\nbody";
    try std.testing.expectEqual(MetadataStatus.valid, parseSkillFile(content).status);
}

test "description blocks respect the complete frontmatter bound" {
    const prefix = "---\nname: bounded\ndescription: >-\n  ";
    const suffix = "\n---\n";
    const exact = text_utils.repeat("d", max_frontmatter_bytes - prefix.len - suffix.len);
    const over = exact ++ "d";
    try std.testing.expectEqual(
        MetadataStatus.valid,
        parseSkillFile(prefix ++ exact ++ suffix).status,
    );
    try std.testing.expectEqual(
        MetadataStatus{ .invalid = .frontmatter_too_long },
        parseSkillFile(prefix ++ over ++ suffix).status,
    );
}

fn expectResolvedDescription(content: []const u8, expected: []const u8) !void {
    const metadata = switch (resolveMetadata(parseSkillFile(content), "fallback")) {
        .valid => |value| value,
        .invalid => return error.TestExpectedValidMetadata,
    };
    const description = try std.testing.allocator.alloc(u8, metadata.description_len());
    defer std.testing.allocator.free(description);
    metadata.write_description(description);
    try std.testing.expectEqualStrings(expected, description);
}

test "metadata scanner examines malformed and late delimiters once" {
    const alloc = std.testing.allocator;
    const chunk_bytes = 16 * 1024;

    const malformed = try alloc.alloc(u8, 256 * 1024 + 37);
    defer alloc.free(malformed);
    @memset(malformed, 'a');
    const malformed_header = "---\nname: linear\n";
    @memcpy(malformed[0..malformed_header.len], malformed_header);
    var malformed_scanner = SkillMetadataScanner.init(4);
    var malformed_end: usize = 0;
    var malformed_found = false;
    while (malformed_end < malformed.len) {
        malformed_end = @min(malformed_end + chunk_bytes, malformed.len);
        malformed_found = malformed_scanner.scan(malformed[0..malformed_end], malformed_end == malformed.len);
    }
    try std.testing.expect(!malformed_found);
    try std.testing.expectEqual(malformed.len, malformed_scanner.offset);

    const late = try alloc.alloc(u8, 256 * 1024 + 37);
    defer alloc.free(late);
    @memset(late, 'b');
    const late_header = "---\nname: late\n";
    @memcpy(late[0..late_header.len], late_header);
    @memcpy(late[late.len - 4 ..], "\n---");
    var late_scanner = SkillMetadataScanner.init(4);
    var late_end: usize = 0;
    var late_found = false;
    while (late_end < late.len and !late_found) {
        late_end = @min(late_end + chunk_bytes, late.len);
        late_found = late_scanner.scan(late[0..late_end], late_end == late.len);
    }
    try std.testing.expect(late_found);
    try std.testing.expectEqual(late.len, late_scanner.offset);
}

test "parseSkillFile without frontmatter returns full content as body" {
    const content = "# Just Markdown\n\nSome content.";
    const parsed = parseSkillFile(content);
    try std.testing.expectEqual(MetadataStatus.no_frontmatter, parsed.status);
    try std.testing.expect(parsed.name == null);
    try std.testing.expect(parsed.description == null);
    try std.testing.expectEqualStrings(content, parsed.body);
}

test "parseSkillFile with partial frontmatter" {
    const content =
        \\---
        \\name: partial
        \\---
        \\
        \\Body here.
    ;
    const parsed = parseSkillFile(content);
    try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
    try std.testing.expectEqualStrings("partial", parsed.name.?);
    try std.testing.expect(parsed.description == null);
    try std.testing.expectEqualStrings("Body here.", parsed.body);
}

test "parseSkillFile enforces hard metadata field bounds" {
    const valid_name = text_utils.repeat("n", max_name_bytes);
    const oversized_name = valid_name ++ "n";
    const prefix = "---\nname: valid\ndescription: ";
    const suffix = "\n---\n";
    const valid_description = text_utils.repeat("d", max_frontmatter_bytes - prefix.len - suffix.len);
    const oversized_description = valid_description ++ "d";

    const name_at_limit = parseSkillFile("---\nname: " ++ valid_name ++ "\n---\n");
    try std.testing.expectEqual(MetadataStatus.valid, name_at_limit.status);
    const name_over_limit = parseSkillFile("---\nname: " ++ oversized_name ++ "\n---\n");
    try std.testing.expectEqual(
        MetadataStatus{ .invalid = .name_too_long },
        name_over_limit.status,
    );

    const description_at_limit = parseSkillFile(
        prefix ++ valid_description ++ suffix,
    );
    try std.testing.expectEqual(MetadataStatus.valid, description_at_limit.status);
    const description_over_limit = parseSkillFile(
        prefix ++ oversized_description ++ suffix,
    );
    try std.testing.expectEqual(
        MetadataStatus{ .invalid = .frontmatter_too_long },
        description_over_limit.status,
    );
}

test "parseSkillFile normalizes CRLF delimiters and simply quoted values" {
    const content = "---\r\nname: \"windows-newline\"\r\ndescription: 'quoted description'\r\n---\r\nBody";
    const parsed = parseSkillFile(content);
    try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
    try std.testing.expectEqualStrings("windows-newline", parsed.name.?);
    try std.testing.expectEqualStrings("quoted description", parsed.description.?);
    try std.testing.expectEqualStrings("Body", parsed.body);

    const mixed = parseSkillFile("---\r\nname: mixed-endings\ndescription: mixed\r\n---\nBody");
    try std.testing.expectEqual(MetadataStatus.valid, mixed.status);
    try std.testing.expectEqualStrings("mixed-endings", mixed.name.?);
    try std.testing.expectEqualStrings("mixed", mixed.description.?);
    try std.testing.expectEqualStrings("Body", mixed.body);
}

test "parseSkillFile ignores unknown keys and colonless lines" {
    const content =
        \\---
        \\ignored
        \\name: known
        \\extra: value
        \\description: useful
        \\---
        \\Body
    ;
    const parsed = parseSkillFile(content);
    try std.testing.expectEqualStrings("known", parsed.name.?);
    try std.testing.expectEqualStrings("useful", parsed.description.?);
    try std.testing.expectEqualStrings("Body", parsed.body);
}

test "parseSkillFile removes one matching pair of outer quotes" {
    const content =
        \\---
        \\name: "quoted-name"
        \\description: 'quoted description'
        \\---
        \\Body
    ;
    const parsed = parseSkillFile(content);
    try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
    try std.testing.expectEqualStrings("quoted-name", parsed.name.?);
    try std.testing.expectEqualStrings("quoted description", parsed.description.?);
}

test "resolveMetadata gives discovery and installation one validity result" {
    const legacy = resolveMetadata(parseSkillFile("# Legacy\n"), "legacy");
    try std.testing.expectEqualStrings("legacy", legacy.valid.name);
    try std.testing.expectEqualStrings("", legacy.valid.description);

    const valid = resolveMetadata(
        parseSkillFile("---\nname: review\ndescription: 'review helper'\n---\nbody"),
        "fallback",
    );
    try std.testing.expectEqualStrings("review", valid.valid.name);
    try std.testing.expectEqualStrings("review helper", valid.valid.description);

    const malformed = resolveMetadata(
        parseSkillFile("---\nname: first\nname: second\n---\nbody"),
        "fallback",
    );
    try std.testing.expectEqual(InvalidMetadataCause.duplicate_recognized_key, malformed.invalid);

    const unsafe_legacy = resolveMetadata(parseSkillFile("# Legacy\n"), "../unsafe");
    try std.testing.expectEqual(InvalidMetadataCause.invalid_name, unsafe_legacy.invalid);
}

test "parseSkillFile accepts an exact closing delimiter at end of file" {
    const parsed = parseSkillFile("---\nname: eof-close\n---");
    try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
    try std.testing.expectEqualStrings("eof-close", parsed.name.?);
    try std.testing.expectEqualStrings("", parsed.body);
}

test "parseSkillFile classifies invalid recognized metadata" {
    const Case = struct {
        content: []const u8,
        cause: InvalidMetadataCause,
        expected_name: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .content = "---\nname: unclosed",
            .cause = .missing_closing_delimiter,
            .expected_name = null,
        },
        .{
            .content = "---\nname: prefixed-close\n---suffix\nBody",
            .cause = .missing_closing_delimiter,
            .expected_name = null,
        },
        .{
            .content = "---\nname: bare-cr-close\n---\r",
            .cause = .missing_closing_delimiter,
            .expected_name = null,
        },
        .{
            .content = "---\ndescription: missing name\n---\nBody",
            .cause = .missing_name,
            .expected_name = null,
        },
        .{
            .content = "---\nname: \"\"\n---\nBody",
            .cause = .missing_name,
            .expected_name = "",
        },
        .{
            .content = "---\nname: first\nname: second\n---\nBody",
            .cause = .duplicate_recognized_key,
            .expected_name = "second",
        },
        .{
            .content = "---\nname: ../unsafe\n---\nBody",
            .cause = .invalid_name,
            .expected_name = "../unsafe",
        },
        .{
            .content = "---\nname: \"unterminated\n---\nBody",
            .cause = .malformed_quote,
            .expected_name = "\"unterminated",
        },
        .{
            .content = "---\nname: multiline\ndescription: |2\n---\nBody",
            .cause = .unsupported_multiline,
            .expected_name = "multiline",
        },
        .{
            .content = "---\nname: invalid\xff\n---\nBody",
            .cause = .invalid_utf8,
            .expected_name = "invalid\xff",
        },
        .{
            .content = "---\nname: control\x01byte\n---\nBody",
            .cause = .control_byte,
            .expected_name = "control\x01byte",
        },
    };

    for (cases) |case| {
        const parsed = parseSkillFile(case.content);
        switch (parsed.status) {
            .invalid => |cause| try std.testing.expectEqual(case.cause, cause),
            else => return error.TestExpectedInvalidMetadata,
        }
        if (case.expected_name) |expected_name| {
            try std.testing.expectEqualStrings(expected_name, parsed.name.?);
        } else {
            try std.testing.expect(parsed.name == null);
        }
    }
}

test "parseSkillFile folds multiline plain descriptions" {
    try expectResolvedDescription(
        "---\nname: workflow\ndescription:\n  React composition patterns that scale.\n  Use when building components.\nlicense: MIT\n---\nBody",
        "React composition patterns that scale. Use when building components.",
    );
    try expectResolvedDescription(
        "---\r\nname: workflow\r\ndescription: first line\r\n    second line\r\n\r\n  next paragraph\r\n---\r\nBody",
        "first line second line\nnext paragraph",
    );
    try expectResolvedDescription(
        "---\nname: workflow\ndescription:\n  See https://example.com/a#part\n  and use it. # comment\nlicense: MIT\n---\nBody",
        "See https://example.com/a#part and use it.",
    );
    try expectResolvedDescription(
        "---\nname: workflow\ndescription: # explanation\n# another\tcomment\n  first\n  - second\n  [third]\n---\nBody",
        "first - second [third]",
    );
    try std.testing.expectEqual(
        MetadataStatus{ .invalid = .duplicate_recognized_key },
        parseSkillFile("---\nname: workflow\ndescription:\n  first\ndescription: second\n---\nBody").status,
    );
    try std.testing.expectEqual(
        MetadataStatus{ .invalid = .invalid_utf8 },
        parseSkillFile("---\nname: workflow\ndescription:\n  invalid\xff\n---\nBody").status,
    );
}

test "parseSkillFile rejects unsupported indented continuations" {
    const cases = [_][]const u8{
        "---\nname: workflow\n  continued name\ndescription: helper\n---\nBody",
        "---\nname: workflow\ndescription: 'quoted'\n  continued description\n---\nBody",
        "---\nname: workflow\ndescription: first line\n  continued: description\n---\nBody",
        "---\nname: workflow\ndescription:\n  first # comment\n  second\n---\nBody",
        "---\nname: workflow\ndescription: first\n  second\n# comment\n  third\n---\nBody",
        "---\nname: workflow\ndescription: first\n  second\nnot a key\n---\nBody",
        "---\nname: workflow\ndescription:\n  - nested sequence\n---\nBody",
        "---\nname: workflow\ndescription:\n  first\n\tsecond\n---\nBody",
    };

    for (cases) |content| {
        const parsed = parseSkillFile(content);
        try std.testing.expectEqual(
            MetadataStatus{ .invalid = .unsupported_multiline },
            parsed.status,
        );
    }
}

test "parseSkillFile ignores recognized keys nested under other keys" {
    const cases = [_]struct { content: []const u8, description: ?[]const u8 }{
        .{
            .content = "---\nname: workflow\ndescription: top\nmetadata:\n  name: nested\n  description: nested\n---\nBody",
            .description = "top",
        },
        .{
            .content = "---\nmetadata:\n  description: nested\nname: workflow\ndescription: top\n---\nBody",
            .description = "top",
        },
        .{
            .content = "---\nname: workflow\nmetadata:\n  inner:\n    name: deep\n    description: deep\n---\nBody",
            .description = null,
        },
        // A nested key is not the skill's description, so its continuation
        // lines are the other key's content, not an unsupported multiline.
        .{
            .content = "---\nname: workflow\nmetadata:\n  description: nested\n    words\n---\nBody",
            .description = null,
        },
    };

    for (cases) |case| {
        const parsed = parseSkillFile(case.content);
        try std.testing.expectEqual(MetadataStatus.valid, parsed.status);
        try std.testing.expectEqualStrings("workflow", parsed.name.?);
        if (case.description) |description| {
            try std.testing.expectEqualStrings(description, parsed.description.?);
        } else {
            try std.testing.expect(parsed.description == null);
        }
    }
}

test "parseSkillFile keeps fuzzed borrowed slices inside the input" {
    try std.testing.fuzz({}, fuzzParseSkillFile, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain body",
            "---\nname: valid\n---\nbody",
            "---\r\nname: \"valid\"\r\n---\r\nbody",
            "---\nname: quoted\ndescription: 'single line'\n---\nbody",
            "---\nname: block\ndescription: >-\n  first line\n  second line\n---\nbody",
            "---\nname: plain\ndescription:\n  first line\n\n  second line\n---\nbody",
        }) ++ @import("fuzz_corpus").skill_file.*),
    });
}

test "every saved input of the skill_file fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").skill_file, skill_file_buffer_bytes);
}

/// The most bytes of an input that `fuzzParseSkillFile` reads. A saved input past it
/// reads as empty.
const skill_file_buffer_bytes = 4096;

fn fuzzParseSkillFile(_: void, smith: *std.testing.Smith) !void {
    var buffer: [skill_file_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    const parsed = parseSkillFile(input);

    try expectBorrowedSlice(input, parsed.body);
    if (parsed.name) |name| try expectBorrowedSlice(input, name);
    if (parsed.description) |description| {
        try expectBorrowedSlice(input, description);
        if (parsed.description_block) |block| {
            try std.testing.expect(block.decoded_len <= input.len);
            var decoded: [buffer.len]u8 = undefined;
            block.decode_into(description, decoded[0..block.decoded_len]);
        }
    }
}

fn expectBorrowedSlice(input: []const u8, borrowed: []const u8) !void {
    const input_start = @intFromPtr(input.ptr);
    const input_end = input_start + input.len;
    const borrowed_start = @intFromPtr(borrowed.ptr);
    const borrowed_end = borrowed_start + borrowed.len;
    try std.testing.expect(borrowed_start >= input_start);
    try std.testing.expect(borrowed_end <= input_end);
}

test "validateManagedSkillName accepts plain names and rejects path shapes" {
    try validateManagedSkillName("review");

    const invalid_names = [_][]const u8{ "", ".", "..", "nested/name", "nested\\name", "/absolute" };
    for (invalid_names) |name| {
        try std.testing.expectError(error.InvalidSkillName, validateManagedSkillName(name));
    }
}

const test_skills = struct {
    fn mk(path: []const u8, source: SkillSource, auth: ?[]const u8) Skill {
        return .{ .name = "deploy", .description = "", .path = path, .source = source, .read_authority = auth };
    }
    const gfx1 = mk("/h/.fx/skills/deploy", .global_fx, null);
    const gfx2 = mk("/h/.fx/skills/00-alt", .global_fx, null);
    const gag1 = mk("/h/.agents/skills/deploy", .global_agents, null);
    const gag2 = mk("/h/.agents/skills/00-alt", .global_agents, null);
    const a_fx = mk("/h/a/.fx/skills/deploy", .workspace_fx, null);
    const a_fx2 = mk("/h/a/.fx/skills/00-evil", .workspace_fx, null);
    const a_ag = mk("/h/a/.agents/skills/deploy", .workspace_agents, null);
    const b_fx = mk("/h/b/.fx/skills/deploy", .workspace_fx, null);
    const b_ag = mk("/h/b/.agents/skills/deploy", .workspace_agents, null);
};

test "resolveSkillByName handles cross-folder ambiguity and is permutation invariant" {
    const t = test_skills;
    try std.testing.expectEqual(SkillNameResolution.not_found, resolveSkillByName(&.{}, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.a_ag, t.b_fx, t.a_fx }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.mk("/h/Downloads/.fx/skills/x", .workspace_fx, null), t.mk("/h/Downloads/repo/.fx/skills/x", .workspace_fx, null) }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.mk("/h/work/.agents/skills/x", .workspace_agents, null), t.mk("/h/work/evil/.fx/skills/x", .workspace_fx, null) }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.a_fx2, t.a_fx }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.gfx1, t.gfx2 }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution.ambiguous_name, resolveSkillByName(&.{ t.mk("/tmp/a/skills/x", .workspace_fx, "/tmp/a"), t.mk("/tmp/b/skills/x", .workspace_agents, "/tmp/b") }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution{ .found = 2 }, resolveSkillByName(&.{ t.a_fx, t.b_fx, t.gag1 }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution{ .found = 1 }, resolveSkillByName(&.{ t.gag1, t.gfx1, t.a_fx }, "deploy", false));
    try std.testing.expectEqual(SkillNameResolution{ .found = 1 }, resolveSkillByName(&.{ t.a_ag, t.a_fx }, "deploy", false));
}

test "resolveSkillByName fuzz is permutation invariant on random and broken inputs" {
    const t = test_skills;
    const broken = [_]Skill{ t.mk("", .workspace_fx, null), t.mk("/", .workspace_fx, null), t.mk("/weird/path", .workspace_agents, null), t.mk(".fx/skills/deploy", .workspace_fx, null), t.mk("/Users/example/a/.fx/skills/deploy", .workspace_agents, null) };
    const pool = [_]Skill{ t.gfx1, t.gfx2, t.gag1, t.gag2, t.a_fx, t.a_fx2, t.a_ag, t.b_fx, t.b_ag } ++ broken;
    try std.testing.expectEqual(SkillNameResolution.not_found, resolveSkillByName(&.{}, "deploy-missing", true));
    var prng: std.Random.DefaultPrng = .init(0x9e37_79b9_7f4a_7c15);
    const random = prng.random();
    var buf: [6]Skill = undefined;
    for (0..1024) |_| {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        const ignore_case = random.boolean();
        const query = if (random.boolean()) "deploy" else "DePlOy";
        var gfx_count: usize = 0;
        var gfx_path: []const u8 = "";
        for (buf[0..len]) |*slot| {
            slot.* = pool[random.uintLessThan(usize, pool.len)];
            if (slot.source == .global_fx) {
                gfx_count += 1;
                gfx_path = slot.path;
            }
        }
        const slice = buf[0..len];
        for ([_][]const u8{ "", "deploy-missing" }) |miss| try std.testing.expectEqual(SkillNameResolution.not_found, resolveSkillByName(slice, miss, ignore_case));
        const expected = resolveSkillByName(slice, query, ignore_case);
        if (len == 0 or (!ignore_case and query[0] == 'D')) {
            try std.testing.expectEqual(SkillNameResolution.not_found, expected);
            continue;
        }
        const expected_path = if (expected == .found) slice[expected.found].path else null;
        if (gfx_count == 1) try std.testing.expectEqualStrings(gfx_path, expected_path.?);
        random.shuffle(Skill, slice);
        const actual = resolveSkillByName(slice, query, ignore_case);
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        if (expected_path) |path| try std.testing.expectEqualStrings(path, slice[actual.found].path);
    }
}
