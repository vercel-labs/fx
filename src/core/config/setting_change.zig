//! The model a picker pick chose, with its speed and effort.

/// The model a picker pick chose, with the speed it chose.
pub const PickedModel = struct {
    model: []const u8,
    fast_mode: bool,
    ultrafast_mode: bool,
    /// The model list was not read, so the pick's effort stands as typed
    /// though no levels are known (`model_capabilities.effortVerdict`).
    effort_stands: bool = false,
    /// Active root/instance missing-model wait generation captured when the
    /// user submitted the pick (0 means no wait existed at submission).
    expected_missing_model_wait_gen: u64 = 0,
};
