//! How the marker that ends a cut tool result is written. `prepareModelOutputWithTruncation` in
//! `src/core/tooling/tool_result_limits.zig` writes it, and `src/core/mcp/tool_result.zig` finds it by its start and
//! end words, so a cut text's cause line never reads the marker. The words sit here, in a shared file that imports
//! nothing, so the writer and the reader use one copy.

/// What the marker starts with. The tool's name, `: original <n> bytes; cap is <n>` and `cut_marker_end` follow.
pub const cut_marker_start = "\n... [tool result truncated for ";

/// What the marker ends with.
pub const cut_marker_end = " bytes]\n";

/// The whole marker as a format string: the tool's name, its original size and the cap, in that order.
pub const cut_marker_format = cut_marker_start ++ "{s}: original {d} bytes; cap is {d}" ++ cut_marker_end;

/// Head+tail cut marker format for unsaved results: tool name, omitted bytes, original bytes, and cap bytes.
pub const head_tail_cut_marker_format = cut_marker_start ++ "{s}: omitted {d} bytes; original {d} bytes; cap is {d}" ++ cut_marker_end;

/// Inline omission marker used inside head+tail stored previews (`result_store.previewHeadTailText`).
pub const omission_marker_start = "\n... [omitted ";
pub const omission_marker_end = " bytes] ...\n";
pub const omission_marker_format = omission_marker_start ++ "{d} of {d}" ++ omission_marker_end;
