//! Every limit of the hooks system, in one place.

/// How many hooks may run at the same moment in one fx process.
pub const max_hooks_running: usize = 8;
/// How many times Stop hooks may continue one turn for one prompt.
pub const max_stop_continuations: u8 = 3;
/// How many hooks one hook file may hold.
pub const max_hooks_per_file: usize = 256;
/// The largest hook file fx reads, in bytes (1 MiB).
pub const max_file_bytes: usize = 1024 * 1024;
/// The most stdout bytes fx keeps from one hook (1 MiB).
pub const max_stdout_bytes: usize = 1024 * 1024;
/// The most stderr bytes fx keeps from one hook (4 KiB).
pub const max_stderr_bytes: usize = 4 * 1024;
/// The most characters of a hook's first stderr line in a message.
pub const max_stderr_chars_in_message: usize = 200;
/// The most characters of reason or context text in a result.
pub const max_text_chars: usize = 10_000;
/// The timeout a hook gets when it sets none, in seconds.
pub const default_timeout_seconds: u32 = 60;
/// The shortest timeout a hook may set, in seconds.
pub const min_timeout_seconds: u32 = 1;
/// The longest timeout a hook may set, in seconds.
pub const max_timeout_seconds: u32 = 600;
