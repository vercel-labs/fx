//! A setting change that waits for its ConfigChange hooks: which setting
//! changes, the fields its hooks see, and the text its apply step reads. The
//! terminal app, `fx acp`, and libfx build the same change for an on/off
//! setting, so it imports nothing from the screen.

/// How a setting's apply step reports itself: the feedback the synchronous path gave. `saved`, `named`, and `none`
/// are the effort's reports; `announce` and `silent` are the statusline's.
pub const SettingFeedback = enum { none, announce, silent, saved, named };

/// The model a picker pick chose, with the speed it chose. It waits behind the effort's check: once the effort is
/// allowed, the model changes with it (RULES H3).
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
