//! The sandbox front door: the policy for shell commands, and the reason lines
//! that say why a run went where it went. Every app imports this file. A remote
//! run is refused until this build has the sandbox.
const policy = @import("policy.zig");
const decide_module = @import("decide.zig");
const copy_consent_module = @import("copy_consent.zig");
const copy_scope_module = @import("copy_scope.zig");
const copy_writer_module = @import("copy_writer.zig");

pub const Policy = policy.Policy;
pub const PlaceError = policy.PlaceError;
pub const Placed = policy.Placed;
pub const ConsentError = policy.ConsentError;
pub const ConsentOutcome = policy.ConsentOutcome;
pub const WorktreeCoverage = policy.WorktreeCoverage;
pub const load = policy.load;
pub const loadForProcess = policy.loadForProcess;

pub const CopyConsent = copy_consent_module;
pub const CopyScope = copy_scope_module;

pub const decide = decide_module.decide;
pub const Request = decide_module.Request;
pub const Decision = decide_module.Decision;
pub const Reason = decide_module.Reason;
pub const reasonLine = decide_module.reasonLine;
pub const timeoutLine = decide_module.timeoutLine;
pub const forceStopLine = decide_module.forceStopLine;

test {
    _ = policy;
    _ = decide_module;
    _ = copy_consent_module;
    _ = copy_scope_module;
    _ = copy_writer_module;
}
