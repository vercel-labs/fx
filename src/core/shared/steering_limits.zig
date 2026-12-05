//! The limits on steering that a host or ACP client sends into a running turn: the text of one steer, how many
//! steers a queue holds, and how many bytes they hold. Both queues take these limits (`src/acp/libfx_steering.zig`
//! and `src/core/hosts/js_host_steering.zig`), so a steer one takes, the other takes too.

pub const max_message_bytes: usize = 64 * 1024;
pub const max_messages: usize = 64;
pub const max_queued_bytes: usize = 1024 * 1024;
