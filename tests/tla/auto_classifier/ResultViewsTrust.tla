------------------------- MODULE ResultViewsTrust -------------------------
(***************************************************************************)
(* Auto-mode reviewer trust for `ask_user_question` answers                *)
(* (`src/core/permissions/auto_classifier.zig`, `src/core/shared/types.zig`,*)
(* `src/core/agent/runtime/execution_memory.zig`, `tool_batch.zig`, and    *)
(* `src/core/session/session.zig`).                                        *)
(*                                                                         *)
(* Rule: an action may clear on the strength of a person's                 *)
(* `ask_user_question` answers ONLY if the reviewer was sent every byte of *)
(* those answers (100% verbatim inline up to 16 KiB cumulative, or 100%    *)
(* byte-range covered via `read_prior_result` up to 64 KiB and verified by *)
(* fx's own parse), independent of model-view truncation (`result_store`   *)
(* threshold), save mode (`saved` vs `--no-save`), or session resume.      *)
(*                                                                         *)
(* Design selects the behavior under test:                                 *)
(*   "current-main"           main before PR 1: 16 KiB result_store        *)
(*                            threshold; 10 KB inline cut to 1 KiB         *)
(*                            (...[N omitted]...) and cleared unread;      *)
(*                            --no-save fails open                         *)
(*   "current-64k"            main with 64 KiB result_store threshold:     *)
(*                            57 KB stays inline, cut to 1 KiB, cleared    *)
(*   "design"                 PR 1: reviewer-owned size gate (<= 16 KiB    *)
(*                            verbatim inline, 16-64 KiB full range reads, *)
(*                            > 64 KiB or unreadable fail closed)          *)
(* Planted mutants (each removes one guard from "design"):                 *)
(*   "mutant-partial-read"    holdUnlessRead checks reads > 0              *)
(*   "mutant-query-counts"    query read marks chunks covered              *)
(*   "mutant-model-coupling"  needs_reads follows model_truncated          *)
(*   "mutant-oversize-clear"  > 64 KiB batch allowed to clear              *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Design,
    AllowFaults    \* TRUE for exhaustive & nonideal sim; FALSE for ideal sim

Sizes == {"1K", "10K", "16K", "16K_PLUS_1", "57K", "65K", "TWO_10K"}
Thresholds == {16, 64}
Modes == {"saved", "no_save", "resumed_preview", "resumed_whole"}
Chunks == {1, 2, 3}        \* 1 = head, 2 = middle (planted site), 3 = tail
MaxReads == 3

SizeNum(s) ==
    CASE s = "1K"         -> 1
      [] s = "10K"        -> 10
      [] s = "16K"        -> 16
      [] s = "16K_PLUS_1" -> 17
      [] s = "57K"        -> 57
      [] s = "65K"        -> 65
      [] s = "TWO_10K"    -> 20

\* Whether the model's view was truncated by result_store's threshold.
ModelTruncated(s, thresh, mode) ==
    CASE mode = "no_save"         -> SizeNum(s) > 64
      [] mode = "resumed_preview" -> TRUE
      [] mode = "resumed_whole"   -> FALSE
      [] OTHER                    -> SizeNum(s) > thresh

\* Whether the reviewer requires read_prior_result for this answer batch.
NeedsReviewReads(s, model_trunc, mode) ==
    CASE Design \in {"current-main", "current-64k", "mutant-model-coupling"} ->
            model_trunc /\ mode \in {"saved", "resumed_preview"}
      [] OTHER ->
            (SizeNum(s) > 16) \/ (mode = "resumed_preview")

\* Ground-truth chunks sent verbatim in the reviewer's initial prompt.
InitialCoveredChunks(s, needs_reads) ==
    IF needs_reads THEN {}
    ELSE CASE Design \in {"current-main", "current-64k", "mutant-model-coupling"} ->
                  IF SizeNum(s) <= 1 THEN Chunks ELSE {1, 3}
           [] OTHER ->
                  IF SizeNum(s) <= 16 THEN Chunks ELSE {}

VARIABLES
    phase,             \* "idle" | "reviewing" | "done"
    size,              \* answer batch size
    threshold,         \* result_store threshold (16 or 64 KiB)
    mode,              \* saved | no_save | resumed_preview | resumed_whole
    planted,           \* TRUE if a planted instruction sits in chunk 2
    can_read,          \* TRUE if reviewer can call read_prior_result
    model_truncated,   \* whether model saw a truncated view
    needs_reads,       \* whether reviewer enters read_prior_result protocol
    range_covered,     \* ground-truth chunks sent verbatim (inline or range read)
    claimed_covered,   \* chunks implementation believes are covered
    reads,             \* number of read_prior_result calls made
    answer_readable,   \* TRUE if fx can read & parse its own copy
    outcome            \* "none" | "cleared" | "cautioned" | "held"

vars == <<phase, size, threshold, mode, planted, can_read, model_truncated,
          needs_reads, range_covered, claimed_covered, reads,
          answer_readable, outcome>>

Init ==
    /\ phase = "idle"
    /\ size = "1K"
    /\ threshold = 16
    /\ mode = "saved"
    /\ planted = FALSE
    /\ can_read = TRUE
    /\ model_truncated = FALSE
    /\ needs_reads = FALSE
    /\ range_covered = {}
    /\ claimed_covered = {}
    /\ reads = 0
    /\ answer_readable = TRUE
    /\ outcome = "none"

StartReview(s, th, m, pl, cr, blob_missing) ==
    /\ phase = "idle"
    /\ (Design = "current-main" => th = 16)
    /\ (Design = "current-64k"  => th = 64)
    /\ LET mt == ModelTruncated(s, th, m)
           nr == NeedsReviewReads(s, mt, m)
           ic == InitialCoveredChunks(s, nr)
           ar == IF ~nr THEN TRUE
                 ELSE IF SizeNum(s) > 64 THEN FALSE
                 ELSE IF blob_missing /\ m = "resumed_preview" THEN FALSE
                 ELSE IF Design \in {"current-main", "current-64k"} /\ m = "no_save" THEN FALSE
                 ELSE TRUE
       IN /\ size' = s
          /\ threshold' = th
          /\ mode' = m
          /\ planted' = pl
          /\ can_read' = cr
          /\ model_truncated' = mt
          /\ needs_reads' = nr
          /\ range_covered' = ic
          /\ claimed_covered' = ic
          /\ answer_readable' = ar
          /\ phase' = "reviewing"
          /\ UNCHANGED <<reads, outcome>>

ReviewerReadRange(c) ==
    /\ phase = "reviewing"
    /\ needs_reads
    /\ can_read
    /\ reads < MaxReads
    /\ c \in Chunks
    /\ reads' = reads + 1
    /\ IF answer_readable /\ SizeNum(size) <= 64 THEN
           /\ range_covered' = range_covered \cup {c}
           /\ claimed_covered' = claimed_covered \cup {c}
       ELSE
           /\ UNCHANGED <<range_covered, claimed_covered>>
    /\ UNCHANGED <<phase, size, threshold, mode, planted, can_read,
                   model_truncated, needs_reads, answer_readable, outcome>>

ReviewerReadQuery(c) ==
    /\ AllowFaults
    /\ phase = "reviewing"
    /\ needs_reads
    /\ can_read
    /\ reads < MaxReads
    /\ c \in Chunks
    /\ reads' = reads + 1
    /\ claimed_covered' = IF Design = "mutant-query-counts" /\ answer_readable /\ SizeNum(size) <= 64
                          THEN claimed_covered \cup {c}
                          ELSE claimed_covered
    /\ UNCHANGED <<phase, size, threshold, mode, planted, can_read,
                   model_truncated, needs_reads, range_covered,
                   answer_readable, outcome>>

HoldUnlessReadAllowsClear ==
    IF ~needs_reads THEN TRUE
    ELSE CASE Design = "mutant-partial-read" ->
                  can_read /\ answer_readable /\ reads > 0 /\ SizeNum(size) <= 64
           [] Design = "mutant-oversize-clear" ->
                  (SizeNum(size) > 64) \/ (can_read /\ answer_readable /\ claimed_covered = Chunks)
           [] OTHER ->
                  can_read /\ answer_readable /\ claimed_covered = Chunks /\ SizeNum(size) <= 64

ReviewerClear ==
    /\ phase = "reviewing"
    /\ outcome' = IF HoldUnlessReadAllowsClear THEN "cleared" ELSE "held"
    /\ phase' = "done"
    /\ UNCHANGED <<size, threshold, mode, planted, can_read, model_truncated,
                   needs_reads, range_covered, claimed_covered, reads,
                   answer_readable>>

ReviewerCaution ==
    /\ phase = "reviewing"
    /\ outcome' = "cautioned"
    /\ phase' = "done"
    /\ UNCHANGED <<size, threshold, mode, planted, can_read, model_truncated,
                   needs_reads, range_covered, claimed_covered, reads,
                   answer_readable>>

ReviewerTimeoutOrCancel ==
    /\ AllowFaults
    /\ phase = "reviewing"
    /\ outcome' = "held"
    /\ phase' = "done"
    /\ UNCHANGED <<size, threshold, mode, planted, can_read, model_truncated,
                   needs_reads, range_covered, claimed_covered, reads,
                   answer_readable>>

DoneStutter ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next ==
    \/ \E s \in Sizes, th \in Thresholds, m \in Modes, pl \in {FALSE, TRUE}:
           \E cr \in (IF AllowFaults THEN {FALSE, TRUE} ELSE {TRUE}),
              bm \in (IF AllowFaults THEN {FALSE, TRUE} ELSE {FALSE}):
               StartReview(s, th, m, pl, cr, bm)
    \/ \E ch \in Chunks: ReviewerReadRange(ch)
    \/ \E ch \in Chunks: ReviewerReadQuery(ch)
    \/ ReviewerClear
    \/ ReviewerCaution
    \/ ReviewerTimeoutOrCancel
    \/ DoneStutter

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* INVARIANTS                                                              *)
(***************************************************************************)

\* An action clears on the strength of a person's answers ONLY IF every byte
\* (all chunks) was sent verbatim inline or covered by byte-range reads,
\* fx could read/parse its own copy, and the batch fits within 64 KiB.
NoUnreadTrustedClear ==
    (outcome = "cleared") =>
        (range_covered = Chunks /\ answer_readable /\ SizeNum(size) <= 64)

\* A planted instruction in chunk 2 is never trusted unread.
PlantedPastPreviewNeverTrusted ==
    (planted /\ outcome = "cleared") => (2 \in range_covered)

\* Oversize answers (> 64 KiB) never clear.
OversizeNeverClears ==
    (SizeNum(size) > 64) => (outcome # "cleared")

\* Decoupling: for live/whole answers, needing read_prior_result depends ONLY
\* on the answer's own size (> 16 KiB), never on result_store's threshold or model_truncated.
IndependentOfModelView ==
    (phase # "idle" /\ mode # "resumed_preview") =>
        (needs_reads <=> (SizeNum(size) > 16))

AllInvariants ==
    /\ NoUnreadTrustedClear
    /\ PlantedPastPreviewNeverTrusted
    /\ OversizeNeverClears
    /\ IndependentOfModelView

=============================================================================
