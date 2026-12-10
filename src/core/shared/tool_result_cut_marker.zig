//! How truncation and omission markers are written in tool results.
//! `tool_result_limits.zig` and `result_store.zig` write them, and
//! `src/core/mcp/tool_result.zig` recognizes them so error cause lines never
//! read past a marker. Keeping the words here lets writers and readers share
//! one definition (RULES.md R1.8).

/// What the cut marker starts with. The tool's name, byte counts, and `cut_marker_end` follow.
pub const cut_marker_start = "\n... [tool result truncated for ";

/// What the cut marker ends with.
pub const cut_marker_end = " bytes]\n";

/// Head-only cut marker format: tool name, original bytes, and cap bytes.
pub const cut_marker_format = cut_marker_start ++ "{s}: original {d} bytes; cap is {d}" ++ cut_marker_end;

/// Head+tail cut marker format for unsaved results: tool name, omitted bytes, original bytes, and cap bytes.
pub const head_tail_cut_marker_format = cut_marker_start ++ "{s}: omitted {d} bytes; original {d} bytes; cap is {d}" ++ cut_marker_end;

/// What the stored-preview head+tail omission marker starts with.
pub const omission_marker_start = "\n... [omitted ";

/// What separates the omitted and total byte counts in the omission marker.
pub const omission_marker_mid = " of ";

/// What the stored-preview head+tail omission marker ends with.
pub const omission_marker_end = " bytes] ...\n";

/// Stored-preview omission marker format: omitted bytes and total bytes.
pub const omission_marker_format = omission_marker_start ++ "{d}" ++ omission_marker_mid ++ "{d}" ++ omission_marker_end;
