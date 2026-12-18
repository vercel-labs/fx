---------------------- MODULE ReleaseHandoff ----------------------
(*
The external handoff in scripts/release_handoff.py, for two runs. Mode "dry-run"
is release-dry-run.yml: `import-one --mode dry-run --run-attempt 1`, no signing,
no publication, and the dry-run signer list. Mode "release" is the opt-in
external mode of release.yml on a push to main, `import-one --mode release
--run-attempt 1`, with its own signer list. Only an opted-in release run uses
it. A run that did not opt in is outside this model.

Transport, both runs: GitHub creates a temporary, unpublished staging draft when
the run starts: fx-staging-dry-run-{run}-1 for a dry run, fx-staging-release-{run}-1
for a release run. The local coordinator uploads each signed bundle to that draft.
GitHub runs `import-one` for each upload, verifies both external targets and all
four builds, and on success discards that run's matching draft. A failed or
interrupted run keeps its draft. Only GitHub creates or deletes a draft. An
offline coordinator cannot send a new bundle.

Receipts: every receipt has signing_eligible=false, in both modes. A receipt is
never authority to sign. Signing and publishing need the gates and the order below.

Isolation: each run checks bundles against its own signer list only. A bundle
signed by the other run's key is refused. Each bundle binds its mode in its signed
handoff, and a bundle whose mode differs from the run's mode is refused. Both
external targets must be accepted with receipts of this run's mode before anything
else happens.

Release run only: native builds must succeed, the check must pass, the
`apple-signing` gate must be approved before signing, and the `release` gate must
be approved before publishing. Signing needs the passed check, so it needs both
verified release receipts. Publishing needs a signed run. Neither mode accepts
an upload from the other mode or an attempt above 1.

GitHub reruns are refused. A fresh dispatch has a new run ID and is a different run. A retry is a local retry only: it imports
again the bundle the run already produced. A retry never re-runs GitHub.

Flow: four builds finish, two on GitHub and two external. Each external target is
imported on its own. An import is accepted or refused for that target alone. A
refused import gets one local retry. The check passes when all four builds are
done, both external targets are accepted, and every native build succeeded. A
target refused after its retry, or a failed native build, fails the run. Nonideal
runs can also cancel, expire, run out of disk, or lose the local connection.

A bundle's content is fixed by the first content delivery for its target. A
transfer that comes out partial is a transient failure and does not fix the content.

Planted faults (constant Fault), each removes one guard:
  skip-upload         the check does not wait for the external imports.
  trust-upload        a bad bundle is accepted.
  accept-release      a bundle whose mode is the other mode is accepted.
  shared-retry        one target's retry discards the other target's accepted import.
  early-advance       the check needs only the two macOS builds.
  rerun               a retry re-runs GitHub and imports the later attempt's bundle.
  coordinator-delete  a refused upload from the coordinator deletes the draft.
  discard-failed      GitHub discards the draft of a failed or interrupted run.
  shared-signers      a bundle signed by the other run's key is accepted.
  ignore-native       a failed native build does not stop the check.
  sign-early          signing starts before the check passes.
  skip-gates          signing and publishing ignore their approvals.
  cleanup-early       release cleanup discards the draft before signing and verification.

Release order: check passes (draft held), sign (a failed signing keeps the draft),
Intel verification (a failure keeps it), publish approval, cleanup (discards the
draft), then the version tag and publish.

The driver also checks rules that this model leaves out, because they are
refusals at the command line and have no state: `--run-attempt 2` is refused.
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Mode, Fault, Conditions
VARIABLES ready, natFailed, got, tries, online, bundle, draft, invalid,
          released, crossed, approved, signedOK, verifiedOK, phase
vars == <<ready, natFailed, got, tries, online, bundle, draft, invalid,
          released, crossed, approved, signedOK, verifiedOK, phase>>

External == {"mac-arm", "linux-x86"}
Native == {"mac-intel", "linux-arm"}
Targets == Native \cup External
Good == "valid"
Partial == "partial"
Bad == {Partial, "wrong-mode", "untrusted", "wrong-attempt", "wrong-digest", "other-signers"}
Stops == {"cancelled", "expired", "disk-full"}
Results == {"none", "ok", "refused"}

Accepts(kind) ==
    \/ kind = Good
    \/ Fault = "trust-upload"
    \/ (kind = "wrong-mode" /\ Fault = "accept-release")
    \/ (kind = "other-signers" /\ Fault = "shared-signers")
Ready ==
    IF Fault = "early-advance" THEN {"mac-intel", "mac-arm"} \subseteq ready
    ELSE ready = Targets
Uploaded == Fault = "skip-upload" \/ \A t \in External : got[t] = "ok"
NativeOk == natFailed = {} \/ Fault = "ignore-native"
Receipts == \A t \in External : got[t] = "ok"

Init ==
    /\ ready = {}
    /\ natFailed = {}
    /\ got = [t \in External |-> "none"]
    /\ tries = [t \in External |-> 1]
    /\ online = TRUE
    /\ bundle = [t \in External |-> "none"]
    /\ draft = "open"
    /\ invalid = FALSE
    /\ released = FALSE
    /\ crossed = FALSE
    /\ approved = {}
    /\ signedOK = FALSE
    /\ verifiedOK = FALSE
    /\ phase = "building"

Finish(t) ==
    /\ phase = "building" /\ t \notin ready
    /\ ready' = ready \cup {t}
    /\ UNCHANGED <<natFailed, got, tries, online, bundle, draft, invalid, released, crossed, approved, signedOK, verifiedOK, phase>>

\* A native build fails. The check cannot pass after this.
NativeFail(t) ==
    /\ phase = "building" /\ t \in Native /\ t \notin natFailed
    /\ natFailed' = natFailed \cup {t}
    /\ UNCHANGED <<ready, got, tries, online, bundle, draft, invalid, released, crossed, approved, signedOK, verifiedOK, phase>>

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
    /\ crossed' = (crossed \/ (Accepts(kind) /\ kind = "other-signers"))
    /\ UNCHANGED <<ready, natFailed, tries, online, approved, signedOK, verifiedOK, phase>>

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
    /\ UNCHANGED <<ready, natFailed, online, draft, invalid, released, crossed, approved, signedOK, verifiedOK, phase>>

\* Only the dry run discards its draft at this point.
Check ==
    /\ phase = "building" /\ Ready /\ Uploaded /\ NativeOk
    /\ phase' = "checked"
    /\ draft' = IF Mode = "dry-run" THEN "discarded" ELSE "open"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

\* GitHub ends a run whose target is refused after its retry, or whose native build failed.
\* The draft is kept for inspection.
Fail ==
    /\ phase = "building"
    /\ ((\E t \in External : got[t] = "refused" /\ tries[t] = 2)
        \/ (natFailed /= {} /\ Fault /= "ignore-native"))
    /\ phase' = "failed"
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

\* An interrupted run keeps its draft.
Stop(reason) ==
    /\ phase = "building" /\ phase' = reason
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

Connection ==
    /\ phase = "building" /\ online' = ~online
    /\ UNCHANGED <<ready, natFailed, got, tries, bundle, draft, invalid, released, crossed, approved, signedOK, verifiedOK, phase>>

\* Release run only. The `apple-signing` gate must be approved, and the check must have passed.
Sign ==
    /\ Mode = "release"
    /\ (phase = "checked" \/ (Fault = "sign-early" /\ phase = "building"))
    /\ (Fault = "skip-gates" \/ "sign" \in approved)
    /\ phase' = "signed"
    /\ signedOK' = TRUE
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, draft, invalid, released, crossed, approved, verifiedOK>>

\* Signing fails (nonideal). The draft is kept, unless the planted fault discards it.
SignFail ==
    /\ Mode = "release" /\ phase = "checked" /\ Conditions = "nonideal"
    /\ (Fault = "skip-gates" \/ "sign" \in approved)
    /\ phase' = "failed"
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

\* Intel verification of the signed archive passes.
Verify ==
    /\ Mode = "release" /\ phase = "signed"
    /\ phase' = "verified"
    /\ verifiedOK' = TRUE
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, draft, invalid, released, crossed, approved, signedOK>>

\* Intel verification fails (nonideal). The draft is kept.
VerifyFail ==
    /\ Mode = "release" /\ phase = "signed" /\ Conditions = "nonideal"
    /\ phase' = "failed"
    /\ draft' = IF Fault = "discard-failed" THEN "discarded" ELSE "retained"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

\* Production cleanup: after verification and the publish approval, before the version tag.
\* The planted fault `cleanup-early` lets it run straight after the check.
Cleanup ==
    /\ Mode = "release"
    /\ ((phase = "verified" /\ "publish" \in approved)
         \/ (Fault = "cleanup-early" /\ phase = "checked"))
    /\ phase' = "cleaned"
    /\ draft' = "discarded"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, invalid, released, crossed, approved, signedOK, verifiedOK>>

\* Tag and publish. Only after cleanup and the publish approval.
Publish ==
    /\ Mode = "release" /\ phase = "cleaned"
    /\ (Fault = "skip-gates" \/ "publish" \in approved)
    /\ phase' = "published"
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, draft, invalid, released, crossed, approved, signedOK, verifiedOK>>

ApproveSign ==
    /\ Mode = "release" /\ phase \in {"building", "checked"} /\ "sign" \notin approved
    /\ approved' = approved \cup {"sign"}
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, draft, invalid, released, crossed, signedOK, verifiedOK, phase>>

ApprovePublish ==
    /\ Mode = "release" /\ phase \in {"building", "checked", "signed", "verified"} /\ "publish" \notin approved
    /\ approved' = approved \cup {"publish"}
    /\ UNCHANGED <<ready, natFailed, got, tries, online, bundle, draft, invalid, released, crossed, signedOK, verifiedOK, phase>>

Body ==
    \/ (\E t \in Targets : Finish(t))
    \/ (\E t \in External : Deliver(t, Good))
    \/ (\E t \in External : Retry(t))
    \/ Check
    \/ Fail
    \/ Sign
    \/ ApproveSign
    \/ ApprovePublish
    \/ (Conditions = "nonideal" /\ \E t \in External, kind \in Bad : Deliver(t, kind))
    \/ (Conditions = "nonideal" /\ \E reason \in Stops : Stop(reason))
    \/ (Conditions = "nonideal" /\ \E t \in Native : NativeFail(t))
    \/ (Conditions = "nonideal" /\ Connection)

\* After the check, a release run signs, verifies, cleans up, publishes, and takes its approvals.
Ship ==
    \/ Sign \/ SignFail \/ Verify \/ VerifyFail \/ Cleanup \/ Publish
    \/ ApproveSign \/ ApprovePublish

Next ==
    IF phase = "building" THEN Body
    ELSE IF Mode = "release" /\ phase \in {"checked", "signed", "verified", "cleaned"} THEN Ship
    ELSE UNCHANGED vars

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ ready \subseteq Targets
    /\ natFailed \subseteq Native
    /\ got \in [External -> Results]
    /\ tries \in [External -> 1..2]
    /\ online \in BOOLEAN
    /\ bundle \in [External -> {"none"} \cup Bad \cup {Good}]
    /\ draft \in {"open", "discarded", "retained"}
    /\ invalid \in BOOLEAN
    /\ released \in BOOLEAN
    /\ crossed \in BOOLEAN
    /\ approved \subseteq {"sign", "publish"}
    /\ signedOK \in BOOLEAN
    /\ verifiedOK \in BOOLEAN
    /\ phase \in {"building", "checked", "signed", "verified", "cleaned", "published", "failed"} \cup Stops

\* Phases that come after a passed check.
Passed == phase \in {"checked", "signed", "verified", "cleaned", "published"}

AllBuildsFirst == Passed => ready = Targets
EachTargetAccepted == Passed => Receipts
OnlyTrusted == ~invalid
ModeBound == ~released
DryRunOnly == Mode = "dry-run" => ~released
SignerIsolation == ~crossed
NativeSuccess == Passed => natFailed = {}
ProtectedGates ==
    /\ (phase \in {"signed", "verified", "cleaned", "published"} => "sign" \in approved)
    /\ (phase \in {"cleaned", "published"} => "publish" \in approved)

\* The draft is discarded only by a passing dry-run check, or by release cleanup after verification.
DiscardOnlyOnPass == draft = "discarded" => (phase = "checked" \/ phase \in {"cleaned", "published"})
\* A passing dry-run check always discards the draft.
CheckedDiscards == (Mode = "dry-run" /\ phase = "checked") => draft = "discarded"
\* A release run keeps its draft until cleanup.
HeldForCleanup == (Mode = "release" /\ phase \in {"checked", "signed", "verified"}) => draft = "open"
\* Release cleanup and publishing come only after signing, verification, and the publish approval.
CleanupOrder ==
    (Mode = "release" /\ phase \in {"cleaned", "published"})
        => (signedOK /\ verifiedOK /\ "publish" \in approved)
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
NoNativeFailure == natFailed = {}
NotPublished == phase /= "published"
NotCleaned == phase /= "cleaned"
=============================================================================
