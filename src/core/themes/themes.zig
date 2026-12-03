//! The themes fx can show and the one way to load them. Outside code
//! imports only this file.

const source = @import("source.zig");

pub const LoadError = source.LoadError;
pub const ModClash = source.ModClash;
pub const Source = source.PinnedSource;
pub const resolveNamed = source.resolveNamed;
pub const themeLoads = source.themeLoads;
pub const validThemeName = source.validThemeName;
pub const findModClashes = source.findModClashes;
pub const findModClashesIn = source.findModClashesIn;

test {
    _ = source;
}
