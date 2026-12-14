//! The replaceable line: the tail line of a transcript notebook that the next
//! trailing replace rewrites (`replaceTrailingTranscriptLine` in `store.zig`).
//! Only the replace and its own append set it. Every other write that puts
//! another entry at the tail, moves one there, removes the replace's own
//! line, or rewrites a tail line that the replace did not write ends it here,
//! so the replace only ever rewrites its own line. A removal of command
//! output needs no call: such an entry ended the line when it was added, so
//! it is never the replace's own.

/// Ends `notebook`'s replaceable line.
pub fn end(notebook: anytype) void {
    notebook.replaceable_last_line = false;
    notebook.replaceable_start = 0;
}
