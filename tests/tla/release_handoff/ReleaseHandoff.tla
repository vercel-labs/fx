---------------------- MODULE ReleaseHandoff ----------------------
(*
The dry-run receiver in scripts/release_handoff.py accepts only
`import-one --mode dry-run --run-attempt 1`:
no production mode, no signing, no publication.

Transport: GitHub creates a temporary, unpublished staging draft when the run
starts. The local coordinator uploads each signed dry-run bundle to that draft.
GitHub runs `import-one` for each upload, verifies both external targets and all
four checks, and on success discards that run's matching draft. A failed or
interrupted run keeps its draft. Only GitHub creates or deletes a draft. An
offline coordinator cannot send a new bundle.

GitHub reruns are refused. A fresh dispatch has a new run ID and is a different run. A retry is a local retry only: it imports
again the bundle the run already produced. A retry never re-runs GitHub.

Flow: four builds finish, two on GitHub and two external. Each external target is
imported on its own. An import is accepted or refused for that target alone. A
refused import gets one local retry. The dry-run check passes when all four builds
are done and both external targets are accepted. A target refused after its retry
fails the run. Nonideal runs can also cancel, expire, run out of disk, or lose the
local connection.

A bundle's content is fixed by the first content delivery for its target. A
transfer that comes out partial is a transient failure and does not fix the content.

Planted faults (constant Fault), each removes one guard:
  skip-upload      the check does not wait for the external imports.
  trust-upload     a bad bundle is accepted.
  accept-release   a release-mode bundle is accepted in dry run.
  shared-retry     one target's retry discards the other target's accepted import.
  early-advance    the check needs only the two macOS builds.
  rerun            a retry re-runs GitHub and imports the later attempt's bundle.
  coordinator-delete  a refused upload from the coordinator deletes the draft.
  discard-failed   GitHub discards the draft of a failed or interrupted run.

The driver also checks two rules that this model leaves out, because they are
refusals at the command line and have no state: `--mode release` and `--run-attempt 2`
are both refused.
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Fault, Conditions
VARIABLES ready, got, tries, online, bundle, draft, invalid, released, phase
vars == <<ready, got, tries, online, bundle, draft, invalid, released, phase>>

External == {"mac-arm", "linux-x86"}
Native == {"mac-intel", "linux-arm"}
Targets == Native \cup External
Good == "valid"
Partial == "partial"
Bad == {Partial, "wrong-mode", "untrusted", "wrong-attempt", "wrong-digest"}
Stops == {"cancelled", "expired", "disk-full"}
Results == {"none", "ok", "refused"}

Accepts(kind) ==
    \/ kind = Good
    \/ Fault = "trust-upload"
    \/ (kind = "wrong-mode" /\ Fault = "accept-release")
Ready ==
    IF Fault = "early-advance" THEN {"mac-intel", "mac-arm"} \subseteq ready
    ELSE ready = Targets
Uploaded == Fault = "skip-upload" \/ \A t \in External : got[t] = "ok"

Init ==
    /\ ready = {}
    /\ got = [t \in External |-> "none"]
    /\ tries = [t \in External |-> 1]
    /\ online = TRUE
    /\ bundle = [t \in External |-> "none"]
    /\ draft = "open"
    /\ invalid = FALSE
    /\ released = FALSE
    /\ phase = "building"

Finish(t) ==
    /\ phase = "building" /\ t \notin ready
    /\ ready' = ready \cup {t}
    /\ UNCHANGED <<got, tries, online, bundle, draft, invalid, released, phase>>

\* One local upload and GitHub's import of one external target. A refused import leaves the others alone.
\* After the content is fixed, only that content can be imported again.
Deliver(t, kind) ==
    /\ phase = "building" /\ online /\ draft = "open"
    /\ t \in External /\ t \in ready /\ got[t] = "none"
    /\ bundle[t] = "none" \/ kind = Partial \/ kind = bundle[t]
    /\ got' = [got EXCEPT ![t] = IF Accepts(kind) THEN "ok" ELSE "refused"]
    /\ bundle' = IF kind = Partial THEN bundle ELSE [bundle EXCEPT ![t] = kind]
    /\ draft' = IF Fault = "coordinator-delete" /\ ~Accepts(kind) THEN "discarded" ELSE draft
    /\ invalid' = (invalid \/ (Accepts(kind) /\ kind /= Good))
    /\ released' = (released \/ (Accepts(kind) /\ kind = "wrong-mode"))
    /\ UNCHANGED <<ready, tries, online, phase>>

\* A local retry of one refused target. It never re-runs GitHub; only the planted
\* fault `rerun` lets the retry import a later attempt's bundle.
Retry(t) ==
    /\ phase = "building" /\ online /\ draft = "open"
    /\ got[t] = "refused" /\ tries[t] = 1
    /\ got' = IF Fault = "shared-retry"
              THEN [u \in External |-> "none"]
              ELSE [got EXCEPT ![t] = "none"]
    /\ bundle' = IF Fault = "rerun"
                 THEN [bundle EXCEPT ![t] = Good]
                 ELSE bundle
    /\ tries' = [tries EXCEPT ![t] = 2]
    /\ UNCHANGED <<ready, online, draft, invalid, released, phase>>

\* GitHub verifies all four checks and discards the run's own draft.
Check ==
    /\ phase = "building" /\ Ready /\ Uploaded
    /\ phase' = "checked"
    /\ draft' = "discarded"
    /\ UNCHANGED <<ready, got, tries, online, bundle, invalid, released>>

\* GitHub ends a run whose target is refused after its retry. The draft is kept for inspection.
Fail ==
    /\ phase = "building"
    /\ \E t \in External : got[t] = "refused" /\ tries[t] = 2
    /\ phase' = "failed"
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, got, tries, online, bundle, invalid, released>>

\* An interrupted run keeps its draft.
Stop(reason) ==
    /\ phase = "building" /\ phase' = reason
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, got, tries, online, bundle, invalid, released>>

Connection ==
    /\ phase = "building" /\ online' = ~online
    /\ UNCHANGED <<ready, got, tries, bundle, draft, invalid, released, phase>>

Body ==
    \/ (\E t \in Targets : Finish(t))
    \/ (\E t \in External : Deliver(t, Good))
    \/ (\E t \in External : Retry(t))
    \/ Check
    \/ Fail
    \/ (Conditions = "nonideal" /\ \E t \in External, kind \in Bad : Deliver(t, kind))
    \/ (Conditions = "nonideal" /\ \E reason \in Stops : Stop(reason))
    \/ (Conditions = "nonideal" /\ Connection)

Next == IF phase = "building" THEN Body ELSE UNCHANGED vars

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ ready \subseteq Targets
    /\ got \in [External -> Results]
    /\ tries \in [External -> 1..2]
    /\ online \in BOOLEAN
    /\ bundle \in [External -> {"none"} \cup Bad \cup {Good}]
    /\ draft \in {"open", "discarded", "retained"}
    /\ invalid \in BOOLEAN
    /\ released \in BOOLEAN
    /\ phase \in {"building", "checked", "failed"} \cup Stops

AllBuildsFirst == phase = "checked" => ready = Targets
EachTargetAccepted == phase = "checked" => \A t \in External : got[t] = "ok"
OnlyTrusted == ~invalid
DryRunOnly == ~released

\* The draft is discarded only by a passing check, never during a run.
DiscardOnlyOnPass == draft = "discarded" => phase = "checked"
\* A passing check always discards the draft.
CheckedDiscards == phase = "checked" => draft = "discarded"
\* A failed or interrupted run keeps its draft.
RetainOnFailure == phase \in ({"failed"} \cup Stops) => draft = "retained"

\* Action property: an accepted import stays accepted. A refusal or retry of one target never undoes another.
AcceptedStays == [][ \A t \in External : got[t] = "ok" => got'[t] = "ok" ]_vars

\* Action property: once a target's content is fixed, a retry never changes it, so no later attempt is imported.
SameBundle == [][ \A t \in External : bundle[t] /= "none" => bundle'[t] = bundle[t] ]_vars

\* Reachability witnesses. Each is expected to be violated, which shows that the path it names can happen.
NotChecked == phase /= "checked"
NotFailed == phase /= "failed"
NoIsolatedRefusal == ~(\E t, u \in External : got[t] = "refused" /\ got[u] = "ok")
NoRetriedAccept == ~(\E t \in External : tries[t] = 2 /\ got[t] = "ok")
NotRetained == draft /= "retained"
=============================================================================
