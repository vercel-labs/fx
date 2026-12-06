//! The engine's image data: the limits on an image, its media type and
//! dimensions read from its bytes, and the images a tool result carries. It
//! reads no file, no environment and no terminal: the host hands in the work
//! on snapshot files through `SnapshotHost`. Outside code imports only this
//! door.

pub const image_data = @import("image_data.zig");
pub const attachment_rules = @import("attachment_rules.zig");
pub const snapshot_host = @import("snapshot_host.zig");
pub const SnapshotHost = snapshot_host.SnapshotHost;
