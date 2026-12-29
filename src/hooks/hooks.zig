//! The front door of the hooks decisions, the part that runs with no I/O,
//! clock, threads, or globals. It imports only std and its own files.

pub const types = @import("types.zig");
pub const file = @import("file.zig");
const match_mod = @import("match.zig");
const identity_mod = @import("identity.zig");
const input_mod = @import("input.zig");
pub const answer = @import("answer.zig");
const merge_mod = @import("merge.zig");
pub const messages = @import("messages.zig");
pub const limits = @import("limits.zig");

pub const Tag = types.Tag;
pub const NotificationKind = types.NotificationKind;
pub const Payload = types.Payload;
pub const Event = types.Event;
pub const IfBroken = types.IfBroken;
pub const Hook = types.Hook;
pub const McpNameRules = types.McpNameRules;
pub const Source = types.Source;

pub const ParsedFile = file.ParsedFile;
pub const Problem = file.Problem;
pub const Loaded = file.Loaded;
pub const OldFormat = file.OldFormat;
pub const Refusal = file.Refusal;
pub const parseFile = file.parseFile;

pub const fits = match_mod.fits;
pub const fitsTool = match_mod.fitsTool;
pub const Fit = match_mod.Fit;
pub const hashInput = identity_mod.hashInput;
pub const encodeInput = input_mod.encodeInput;

pub const Exit = answer.Exit;
pub const NotStarted = answer.NotStarted;
pub const Output = answer.Output;
pub const Cause = answer.Cause;
pub const Answer = answer.Answer;
pub const readAnswer = answer.readAnswer;

pub const Outcome = merge_mod.Outcome;
pub const Denial = merge_mod.Denial;
pub const Verdict = merge_mod.Verdict;
pub const Answered = merge_mod.Answered;
pub const Place = merge_mod.Place;
pub const merge = merge_mod.merge;

test {
    _ = @import("types.zig");
    _ = @import("file.zig");
    _ = @import("match.zig");
    _ = @import("identity.zig");
    _ = @import("input.zig");
    _ = @import("answer.zig");
    _ = @import("merge.zig");
    _ = @import("messages.zig");
    _ = @import("limits.zig");
    _ = @import("words.zig");
}
