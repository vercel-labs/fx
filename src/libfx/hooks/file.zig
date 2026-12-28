//! Parses one hooks file from its bytes, converts the old format, and names
//! the problems a hook file can have. Nothing here reads a file.

const std = @import("std");
const limits = @import("limits.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// One problem that stops an event or one hook from running, or is reported in
/// the list of problems. The slices are allocated in the parse arena.
pub const Problem = struct {
    place: Place,
    wrong: Wrong,

    /// Where the problem is: at an event list, or at one hook in an event list.
    pub const Place = union(enum) {
        event: []const u8,
        hook: struct { event: []const u8, index: usize, id: ?[]const u8 },
    };

    /// What is wrong, without the file name or the final sentence.
    pub const Wrong = union(enum) {
        unknown_event,
        unknown_key: []const u8,
        no_id,
        no_command,
        bad_id: []const u8,
        nul_byte: []const u8,
        bad_timeout: []const u8,
        invalid_value: []const u8,
        duplicate_id: []const u8,
    };
};

/// A file that parsed. `hooks` follows file order; `problems` names each hook
/// or event that does not run.
pub const Loaded = struct {
    hooks: []const types.Hook,
    problems: []const Problem,
};

/// A file in the old format, with the same hooks in the new format and each
/// event that fx does not have any more.
pub const OldFormat = struct {
    new_text: []const u8,
    removed_events: []const []const u8,
};

/// Why a whole hook file cannot be used. The host gives the last three, when
/// it cannot read the file at all.
pub const Refusal = union(enum) {
    invalid_json: struct { line: usize },
    duplicate_key: struct { line: usize, key: []const u8 },
    too_many_hooks: usize,
    not_an_object,
    is_folder,
    too_large,
    no_permission,
};

/// What reading one hook file gives.
pub const ParsedFile = union(enum) {
    hooks: Loaded,
    old_format: OldFormat,
    refused: Refusal,
};

/// Reads the bytes of one hook file, without reading the file itself.
/// Returns `.hooks` with the hooks in file order and a problem for each hook
/// or event that does not run, `.old_format` with the converted new text and
/// the removed events, or `.refused` with why the whole file cannot be used.
/// Every slice in the result is allocated in `arena`; `bytes` is borrowed only
/// during the call. Implementation in slice 4.
pub fn parseFile(arena: Allocator, bytes: []const u8) Allocator.Error!ParsedFile {
    _ = arena;
    _ = bytes;
    _ = limits.max_file_bytes;
    @panic("built in slice 4");
}
