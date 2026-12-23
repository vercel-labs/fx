const builtin = @import("builtin");

/// Whether tables built at compile time are packed as small as they can be.
/// Packing searches everything packed so far for each string, in the
/// compiler's interpreter, which was most of a Debug build's time. A Debug
/// build skips it and holds the same values in more bytes. Unit tests keep
/// it, so they check the tables that ship.
pub const enabled = builtin.optimize != .debug or builtin.is_test;
