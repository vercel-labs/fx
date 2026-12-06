//! The engine's image data: the limits on an image, its media type and
//! dimensions read from its bytes, and the images a tool result carries. It
//! reads no file, no environment and no terminal. Outside code imports only
//! this door.

pub const image_data = @import("image_data.zig");
pub const attachment_rules = @import("attachment_rules.zig");
