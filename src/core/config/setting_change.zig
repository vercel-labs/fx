//! A setting change that waits for its ConfigChange hooks: which setting
//! changes, the fields its hooks see, and the text its apply step reads. The
//! terminal app, `fx acp`, and libfx build the same change for an on/off
//! setting, so it imports nothing from the screen.

const settings_catalog = @import("settings_catalog.zig");
const types = @import("../shared/types.zig");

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

/// A setting change: which setting, the hook fields it presents (`source`, `old_value`, `new_value`, and the key, which
/// is the setting's tag name), and the text its apply step reads (`value`). `effort` is set for the effort setting and
/// for a picker pick's speed step, which carries the pick's effort on to the model. `picked` is set for a model picker
/// pick. The strings are borrowed when a change starts; the pending change owns copies.
pub const SettingChange = struct {
    setting: settings_catalog.SettingId,
    source: []const u8,
    old_value: []const u8,
    new_value: []const u8,
    value: []const u8,
    effort: ?types.ReasoningEffort = null,
    feedback: SettingFeedback = .none,
    picked: ?PickedModel = null,
};

/// The text an on/off setting shows when it is `enabled`, and the text it had before it changed to `enabled`.
pub fn onOffText(enabled: bool) []const u8 {
    return if (enabled) "on" else "off";
}

pub fn previousOnOff(enabled: bool) []const u8 {
    return if (enabled) "off" else "on";
}

/// The ConfigChange fields of an on/off setting turning to `enabled`. Its text is static, so the change borrows nothing.
/// A caller that adds to it (a picker pick's effort or model) sets those fields itself.
pub fn onOffSettingChange(setting: settings_catalog.SettingId, enabled: bool) SettingChange {
    const text = onOffText(enabled);
    return .{
        .setting = setting,
        .source = "settings",
        .old_value = previousOnOff(enabled),
        .new_value = text,
        .value = text,
    };
}
