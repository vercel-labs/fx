//! The front door of libfx's host socket types: what a host tells libfx it
//! can do (`Capabilities`), the services it hands in (URL opening, the
//! terminal title, the secret store, the clipboard, and binary payloads), and
//! the target facts its capabilities come from. Outside code reaches them
//! only through these names, and hosts use `lib.host`.

pub const host_attachments = @import("host_attachments.zig");
