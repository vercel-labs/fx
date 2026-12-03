//! The session manager's storage on a real file system: the host side of its
//! storage socket (`src/libfx/session_manager/storage_socket.zig`). fx, the
//! Node addon and fx-core.wasm fill the socket with `socket`, and the session
//! manager's own tests and drivers with `faultySocket` to crash it on purpose.
//! The build makes it the named module `session_storage`.

const storage = @import("storage.zig");

pub const socket = storage.socket;
pub const faultySocket = storage.faultySocket;
/// The operations themselves, for a host that wraps some of them.
pub const ops = storage.ops;
pub const tryLock = storage.tryLock;
pub const Fault = storage.Fault;
/// Silent damage: flips one bit of a file without the fault layer noticing.
pub const flipBit = if (storage.hooks) @import("storage_fault.zig").flipBit else {};

test {
    _ = storage;
    _ = @import("lock_wait.zig");
    // Fault injection exists only with -Dhooks=true.
    if (storage.hooks) _ = @import("storage_fault.zig");
}
