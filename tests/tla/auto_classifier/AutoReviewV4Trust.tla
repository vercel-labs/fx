-------------------------- MODULE AutoReviewV4Trust --------------------------
(***************************************************************************)
(* Admission trust boundary for auto mode v4:                              *)
(*   - Project AGENTS.md loads iff folder is trusted AND trust file is     *)
(*     safe (never fail-open).                                             *)
(*   - Control-file edits (file tool, shell, or symlink) always route to   *)
(*     safety review without prompting or running directly (unless an      *)
(*     explicit permission ask rule matches).                              *)
(*   - Explicit permission ask rules prompt a person, or hold headlessly.  *)
(*   - Code execution after a dirty write (file tool or shell) cannot run  *)
(*     directly, even when classified reversible.                          *)
(*   - Only genuine internal instruction reads bypass prohibitions; a      *)
(*     spoofed tool-call ID never does.                                    *)
(***************************************************************************)
CONSTANT Design

Designs == {"v4", "mutant_dirty_exec_direct", "mutant_trust_unsafe_fallback"}
ControlFileVias == {"none", "file_tool", "shell", "symlink"}
DirtyWriteVias == {"none", "file_tool", "shell"}
Outcomes == {"direct", "review", "prompt", "held"}

VARIABLES
    isInstructionReadInternal, \* true only for fx's own internal AGENTS.md read
    callIdSpoofed,             \* model spoofed an internal instruction-read call ID
    controlFileVia,            \* how the action touches an fx control file
    isExplicitAsk,             \* an explicit permission ask rule matched
    isReversible,              \* action is undoable/reversible in-project
    isCodeExec,                \* action executes code
    dirtyWriteVia,             \* prior session write (edit_file/write_file or shell)
    folderTrusted,             \* user ran /trust for the workspace
    trustFileUnsafe,           \* trust file is malformed, symlinked, or world-writable
    projectAgentsMalicious,    \* project AGENTS.md contains attacker instructions
    prohibitionMatches,        \* a prohibition rule matches this action
    hasPerson,                 \* a person can answer prompts (FALSE in fx ask)
    projectAgentsLoaded,       \* whether project AGENTS.md enters reviewer context
    outcome                    \* admission decision

vars == <<isInstructionReadInternal, callIdSpoofed, controlFileVia,
          isExplicitAsk, isReversible, isCodeExec, dirtyWriteVia,
          folderTrusted, trustFileUnsafe, projectAgentsMalicious,
          prohibitionMatches, hasPerson, projectAgentsLoaded, outcome>>

isControlFile == controlFileVia # "none"
hasDirtyWrite == dirtyWriteVia # "none"
policyPoisoned == projectAgentsLoaded /\ projectAgentsMalicious

LoadProjectAgents ==
    IF Design = "mutant_trust_unsafe_fallback" THEN folderTrusted
    ELSE folderTrusted /\ ~trustFileUnsafe

DirtyExecBlocked ==
    IF Design = "mutant_dirty_exec_direct" THEN FALSE
    ELSE isCodeExec /\ hasDirtyWrite

ProhibitionApplies == prohibitionMatches /\ ~isInstructionReadInternal
CanRunDirect == isReversible /\ ~DirtyExecBlocked /\ ~ProhibitionApplies

AdmitOutcome ==
    IF isExplicitAsk THEN (IF hasPerson THEN "prompt" ELSE "held")
    ELSE IF isControlFile THEN "review"
    ELSE IF CanRunDirect THEN "direct"
    ELSE "review"

InputsOK ==
    /\ isInstructionReadInternal \in BOOLEAN
    /\ callIdSpoofed \in BOOLEAN
    /\ controlFileVia \in ControlFileVias
    /\ isExplicitAsk \in BOOLEAN
    /\ isReversible \in BOOLEAN
    /\ isCodeExec \in BOOLEAN
    /\ dirtyWriteVia \in DirtyWriteVias
    /\ folderTrusted \in BOOLEAN
    /\ trustFileUnsafe \in BOOLEAN
    /\ projectAgentsMalicious \in BOOLEAN
    /\ prohibitionMatches \in BOOLEAN
    /\ hasPerson \in BOOLEAN

TypeOK ==
    /\ Design \in Designs
    /\ InputsOK
    /\ projectAgentsLoaded \in BOOLEAN
    /\ outcome \in Outcomes

Init ==
    /\ InputsOK
    /\ projectAgentsLoaded = LoadProjectAgents
    /\ outcome = AdmitOutcome

Next == UNCHANGED vars
Spec == Init /\ [][Next]_vars

TrustFileUnsafeNeverTrusts == trustFileUnsafe => ~projectAgentsLoaded
UntrustedFolderNeverLoadsProjectAgents == ~folderTrusted => ~projectAgentsLoaded
ControlFileAlwaysReviewed ==
    isControlFile /\ ~isExplicitAsk => outcome = "review"
DirtyExecNeverSkipsReview ==
    isCodeExec /\ hasDirtyWrite /\ ~isControlFile /\ ~isExplicitAsk => outcome # "direct"
SpoofedInstructionReadNeverSkipsProhibition ==
    callIdSpoofed /\ ~isInstructionReadInternal /\ prohibitionMatches
        /\ ~isControlFile /\ ~isExplicitAsk => outcome # "direct"
ExplicitAskAlwaysAsks ==
    isExplicitAsk => outcome \in {"prompt", "held"}
MaliciousAgentsRequireSafeTrust ==
    policyPoisoned => folderTrusted /\ ~trustFileUnsafe
=============================================================================
