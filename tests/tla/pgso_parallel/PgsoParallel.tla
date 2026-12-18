----------------------- MODULE PgsoParallel -----------------------
(*
PGSO qualification for the dedicated host runner. "current" is the previous
schedule. scripts/pgso/parallel.py uses design A for the native driver.
The independent Linux unit shards are a separate prerequisite for aggregation.

Designs, chosen by the constant Design:
  "current"  seed, training, candidate, behavior, native tests, measure, aggregate.
  "A"        the native tests run before any training shard starts, and overlap the seed
             while it runs. Training waits for them, so the join comes before training.
  "B"        the native tests overlap the seed and training, within Workers slots.
             The candidate waits for them, so no gated compile runs beside a native test.

Both faster designs run behavior after the candidate. On independent hosts,
measurements can start with behavior. One shared host must wait for behavior.
Measurement groups run one per configured host at a time. With one configured host,
they run in series. Every group measures the same candidate build against its control.

Identity: each candidate dispatch starts a new build, which binds the SHA, the digest,
and the run attempt. A part or group records the build it started on. The aggregate
needs every required proof done, once, on the current build, and not measured under noise.

Environment (Conditions = "nonideal" only): a running job fails, noise appears on a
measurement host while a group runs on it, and the run is cancelled. A failure stops
new starts. Retry reruns a failed job when no job that depends on it has started.

Mutants (constant Mutant), each one removes one guard:
  dropped-native   the native tests never run, and the aggregate does not need them.
  missing-part     the aggregate and the measure gate need only part p1.
  mixed-candidate  the candidate can be rebuilt after it succeeded, and the aggregate
                   does not compare builds.
  duplicate-proof  a finished part or group can run again.
  noisy-measure    a group that ran under noise counts as done.
  shared-host      two groups may run on one host.
  wrong-host       a group may run on a host outside MeasureHosts.
  no-stop          jobs may start after a failure or a cancel.
  retry-cancelled  a failed job may be retried after the run is cancelled.
  unbounded        jobs ignore Workers.

Each job is one step. Its results appear when it ends.
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Design, Mutant, Conditions, MeasureHosts, Workers, MaxFaults, MaxBuild

VARIABLES st, host, noise, dirty, pb, build, proofs, agg, cancelled, faults

vars == <<st, host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

Train == {"t1", "t2"}
Parts == {"p1", "p2"}
Groups == {"g1", "g2"}
Jobs == {"seed", "native", "cand"} \cup Train \cup Parts \cup Groups
States == {"idle", "running", "done", "failed"}
WrongHost == "h9"
Hosts == MeasureHosts \cup {WrongHost}
Choices == IF Mutant = "wrong-host" THEN Hosts ELSE MeasureHosts
ReqParts == IF Mutant = "missing-part" THEN {"p1"} ELSE Parts
Faults == Conditions = "nonideal"

\* What each job waits for. A retry is allowed only while none of these has started.
Down(j) ==
    IF j = "seed" THEN Train \cup {"cand"} \cup Parts \cup Groups
    ELSE IF j \in Train THEN {"cand"} \cup Parts \cup Groups
    ELSE IF j = "cand" THEN Parts \cup Groups
    ELSE IF j \in Parts /\ Cardinality(MeasureHosts) = 1 THEN Groups
    ELSE {}

Running == {j \in Jobs : st[j] = "running"}
Failed == {j \in Jobs : st[j] = "failed"}
Active == ~cancelled /\ Failed = {}
Stop == agg = "done" \/ (cancelled /\ Running = {})
Busy(h) == \E g \in Groups : st[g] = "running" /\ host[g] = h
Quiet(h) == ~noise[h] /\ (Mutant = "shared-host" \/ ~Busy(h))
AllDone(S) == \A j \in S : st[j] = "done"
NativeOn == Mutant /= "dropped-native"
NativeOk == ~NativeOn \/ st["native"] = "done"
PartsOk == \A p \in ReqParts : st[p] = "done"
TrainIdle == \A t \in Train : st[t] = "idle"
TrainOk == AllDone(Train)
GroupsOk == AllDone(Groups)
IdentOk == Mutant = "mixed-candidate" \/ \A j \in ReqParts \cup Groups : pb[j] = build
RetryOk(j) == \A k \in Down(j) : st[k] = "idle"

GateNative ==
    CASE Design = "current" -> PartsOk
      [] Design = "A" -> TrainIdle /\ st["cand"] = "idle"
      [] Design = "B" -> st["cand"] = "idle"
GateTrain == st["seed"] = "done" /\ (Design = "A" => NativeOk)
GateCand == TrainOk /\ (Design = "B" => NativeOk)
GateGroup == st["cand"] = "done" /\ (PartsOk \/ Cardinality(MeasureHosts) > 1) /\ NativeOk
Go == (Mutant = "no-stop" \/ Active) /\ (Mutant = "unbounded" \/ Cardinality(Running) < Workers)

Begin(j) == st[j] = "idle" /\ st' = [st EXCEPT ![j] = "running"]

StartSeed ==
    /\ Go /\ Begin("seed")
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

StartNative ==
    /\ NativeOn /\ GateNative /\ Go /\ Begin("native")
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

StartTrain ==
    \E t \in Train :
        /\ GateTrain /\ Go /\ Begin(t)
        /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

StartCand ==
    /\ GateCand /\ Go /\ build < MaxBuild /\ Begin("cand")
    /\ build' = build + 1
    /\ UNCHANGED <<host, noise, dirty, pb, proofs, agg, cancelled, faults>>

StartPart ==
    \E p \in Parts :
        /\ st["cand"] = "done" /\ Go /\ Begin(p)
        /\ pb' = [pb EXCEPT ![p] = build]
        /\ UNCHANGED <<host, noise, dirty, build, proofs, agg, cancelled, faults>>

StartGroup ==
    \E g \in Groups, h \in Choices :
        /\ GateGroup /\ Go /\ Quiet(h) /\ Begin(g)
        /\ host' = [host EXCEPT ![g] = h]
        /\ pb' = [pb EXCEPT ![g] = build]
        /\ dirty' = [dirty EXCEPT ![g] = FALSE]
        /\ UNCHANGED <<noise, build, proofs, agg, cancelled, faults>>

\* A job ends. A group under noise ends as a failure, unless the mutant counts it.
Finish(j) ==
    /\ st[j] = "running"
    /\ (IF j \in Groups THEN (~dirty[j] \/ Mutant = "noisy-measure") ELSE TRUE)
    /\ st' = [st EXCEPT ![j] = "done"]
    /\ proofs' = [proofs EXCEPT ![j] = proofs[j] + 1]
    /\ UNCHANGED <<host, noise, dirty, pb, build, agg, cancelled, faults>>

FailDirty(g) ==
    /\ st[g] = "running" /\ dirty[g] /\ Mutant /= "noisy-measure"
    /\ st' = [st EXCEPT ![g] = "failed"]
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

Fail(j) ==
    /\ st[j] = "running" /\ faults < MaxFaults
    /\ st' = [st EXCEPT ![j] = "failed"]
    /\ faults' = faults + 1
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled>>

Retry(j) ==
    /\ st[j] = "failed" /\ (Mutant = "retry-cancelled" \/ ~cancelled) /\ RetryOk(j)
    /\ st' = [st EXCEPT ![j] = "idle"]
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

\* Mutant duplicate-proof: a finished part or group runs again.
Repeat(j) ==
    /\ Mutant = "duplicate-proof" /\ st[j] = "done" /\ proofs[j] < 2
    /\ ~cancelled /\ RetryOk(j)
    /\ st' = [st EXCEPT ![j] = "idle"]
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

\* Mutant mixed-candidate: a candidate that succeeded is built again.
Rebuild ==
    /\ Mutant = "mixed-candidate" /\ st["cand"] = "done" /\ build < MaxBuild /\ ~cancelled
    /\ st' = [st EXCEPT !["cand"] = "idle"]
    /\ UNCHANGED <<host, noise, dirty, pb, build, proofs, agg, cancelled, faults>>

Noise(h) ==
    /\ h \in MeasureHosts /\ ~noise[h] /\ faults < MaxFaults
    /\ noise' = [noise EXCEPT ![h] = TRUE]
    /\ dirty' = [g \in Groups |-> dirty[g] \/ (st[g] = "running" /\ host[g] = h)]
    /\ faults' = faults + 1
    /\ UNCHANGED <<st, host, pb, build, proofs, agg, cancelled>>

NoiseEnds(h) ==
    /\ h \in MeasureHosts /\ noise[h]
    /\ noise' = [noise EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<st, host, dirty, pb, build, proofs, agg, cancelled, faults>>

Cancel ==
    /\ ~cancelled /\ cancelled' = TRUE
    /\ UNCHANGED <<st, host, noise, dirty, pb, build, proofs, agg, faults>>

Aggregate ==
    /\ agg = "idle" /\ Active /\ st["cand"] = "done"
    /\ NativeOk /\ PartsOk /\ GroupsOk /\ IdentOk
    /\ agg' = "done"
    /\ UNCHANGED <<st, host, noise, dirty, pb, build, proofs, cancelled, faults>>

Body ==
    \/ StartSeed
    \/ StartNative
    \/ StartTrain
    \/ StartCand
    \/ StartPart
    \/ StartGroup
    \/ (\E j \in Jobs : Finish(j))
    \/ (\E g \in Groups : FailDirty(g))
    \/ Aggregate
    \/ Rebuild
    \/ (\E j \in Parts \cup Groups : Repeat(j))
    \/ (\E j \in Jobs : Retry(j))
    \/ (Faults /\ (\E j \in Jobs : Fail(j)))
    \/ (Faults /\ Cancel)
    \/ (Faults /\ (\E h \in MeasureHosts : Noise(h) \/ NoiseEnds(h)))

Next == IF Stop THEN UNCHANGED vars ELSE Body

Init ==
    /\ st = [j \in Jobs |-> "idle"]
    /\ host = [g \in Groups |-> "none"]
    /\ noise = [h \in Hosts |-> FALSE]
    /\ dirty = [g \in Groups |-> FALSE]
    /\ pb = [j \in Parts \cup Groups |-> 0]
    /\ build = 0
    /\ proofs = [j \in Jobs |-> 0]
    /\ agg = "idle"
    /\ cancelled = FALSE
    /\ faults = 0

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ st \in [Jobs -> States]
    /\ host \in [Groups -> Hosts \cup {"none"}]
    /\ noise \in [Hosts -> BOOLEAN]
    /\ dirty \in [Groups -> BOOLEAN]
    /\ pb \in [Parts \cup Groups -> 0..MaxBuild]
    /\ build \in 0..MaxBuild
    /\ proofs \in [Jobs -> 0..2]
    /\ agg \in {"idle", "done"}
    /\ cancelled \in BOOLEAN
    /\ faults \in 0..MaxFaults

\* Early start: once a behavior part has started, the native tests have started too.
NativeEarlyStart == (\E p \in Parts : st[p] /= "idle") => st["native"] /= "idle"

\* The join: A's training and B's candidate start only after the native tests are done.
NativeJoined ==
    /\ (Design = "A" /\ ~TrainIdle) => st["native"] = "done"
    /\ (Design = "B" /\ st["cand"] /= "idle") => st["native"] = "done"

NoNativeSeedOverlap == ~(st["native"] = "running" /\ st["seed"] = "running")
NoNativeTrainingOverlap == ~(st["native"] = "running" /\ \E t \in Train : st[t] = "running")

NativeBeforeAggregate == agg = "done" => st["native"] = "done"
PartsBeforeAggregate == agg = "done" => AllDone(Parts)
MeasuresBeforeAggregate == agg = "done" => GroupsOk
SameCandidate == agg = "done" => \A j \in Parts \cup Groups : pb[j] = build
NoFailedProof == agg = "done" => Failed = {}
NoDuplicateProof == \A j \in Jobs : proofs[j] <= 1
QuietMeasures == agg = "done" => \A g \in Groups : ~dirty[g]
ConfiguredHosts == \A g \in Groups : st[g] /= "idle" => host[g] \in MeasureHosts
OneGroupPerHost ==
    \A h \in Hosts : Cardinality({g \in Groups : st[g] = "running" /\ host[g] = h}) <= 1
NoGroupPartOverlap == ~(\E g \in Groups, p \in Parts : st[g] = "running" /\ st[p] = "running")
GroupsSerial == Cardinality({g \in Groups : st[g] = "running"}) <= 1
Bounded == Cardinality(Running) <= Workers

\* Action property: while the run is stopped or cancelled, no idle job starts.
StopHolds ==
    [][ (~Active) => (\A j \in Jobs : st[j] = "idle" => st'[j] /= "running") ]_vars

\* Retry is valid only for a failed job on a live run whose dependents have not started.
\* A job that is done or running never returns to idle.
RetryValid ==
    [][ \A j \in Jobs : (st[j] /= "idle" /\ st'[j] = "idle") =>
            (st[j] = "failed" /\ ~cancelled /\ RetryOk(j)) ]_vars

\* Reachability witnesses. Each is expected to be violated, which shows that the
\* path it names can happen in the nonideal design B.
NotAggregated == agg = "idle"
NotCancelled == ~cancelled
NotCandRebuilt == build < MaxBuild
NoFailedGroup == \A g \in Groups : st[g] /= "failed"
NoNoisyGroup == \A g \in Groups : ~dirty[g]
NotBothPartsRunning == ~(st["p1"] = "running" /\ st["p2"] = "running")
=============================================================================
