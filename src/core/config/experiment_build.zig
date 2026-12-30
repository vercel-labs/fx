const builtin = @import("builtin");
const options = @import("build_options");

// Only the native fx executable follows the release channel. Unit tests exercise
// both states, and libfx has its own capability gates, not a user profile.
pub const included = builtin.is_test or options.libfx or options.include_experiments;

pub const native = !options.libfx and included;
pub const early_start_built = native and !@import("../hosts/target.zig").is_wasm;
