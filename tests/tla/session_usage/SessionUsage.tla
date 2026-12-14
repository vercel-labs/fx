---------------------------- MODULE SessionUsage ----------------------------
(***************************************************************************)
(* Who billed each request of one session                                  *)
(* (src/core/session_usage/session_usage.zig, src/core/session/            *)
(* session_adapter.zig recordUsage, D121 in                                *)
(* tests/tla/session_manager/system-design.md).                            *)
(*                                                                         *)
(* A provider answers requests, some of them named by an id. A named       *)
(* request's evidence can come again, such as a repeated confirmation or a *)
(* confirmed price after a pending one. fx records each delivery into its  *)
(* ledger and writes the ledger with the D92 totals as one `set usage`     *)
(* line, so a kill at any point keeps what was written. A resume reads the *)
(* newest line back. The ledger keeps at most MaxOpen named requests open; *)
(* the oldest then settles, and its id is forgotten.                       *)
(*                                                                         *)
(* fx assumes a request's evidence comes again only while the request is   *)
(* still open. LateDuplicates drops that assumption, which shows the bound *)
(* is real: a late duplicate counts twice.                                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Named,          \* requests the provider names by an id
    Unnamed,        \* requests it names by none
    MaxOpen,        \* named requests the ledger keeps open
    MaxDeliveries,  \* deliveries of one named request's evidence
    MaxCrashes,
    LateDuplicates, \* evidence may come again after its request settled
    Bug

ASSUME Named \cap Unnamed = {}
ASSUME MaxOpen \in Nat \ {0} /\ MaxDeliveries \in Nat \ {0} /\ MaxCrashes \in Nat
ASSUME LateDuplicates \in BOOLEAN
ASSUME Bug \in {"none", "replay-on-resume", "no-dedupe", "count-replaced", "totals-apart", "keep-first"}

Requests == Named \cup Unnamed
Prices == {"pending", "reported"}
Entry == [req : Requests, price : Prices]

VARIABLES
    up,         \* fx is running
    crashes,
    delivered,  \* [Requests -> Nat]: deliveries the provider made
    newest,     \* [Requests -> Prices \cup {"none"}]: its newest evidence
    mopen,      \* the running ledger's open requests, oldest first
    msettled,   \* [Requests -> Nat]: how often its settled sums count each
    mtotals,    \* [Requests -> Nat]: how often its D92 totals count each
    sopen,      \* the same three, as the newest saved line holds them
    ssettled,
    stotals,
    owed,       \* Bug "totals-apart": the totals wait for a second write
    recorded    \* requests a write recorded

vars == <<up, crashes, delivered, newest, mopen, msettled, mtotals, sopen, ssettled, stotals, owed, recorded>>

None == [r \in Requests |-> 0]

OpenReqs(open) == {open[i].req : i \in 1..Len(open)}
IndexOf(open, r) == CHOOSE i \in 1..Len(open) : open[i].req = r
Counted(open, settled, r) == settled[r] + Cardinality({i \in 1..Len(open) : open[i].req = r})
Bump(f, r) == [f EXCEPT ![r] = @ + 1]

(* Ledger.record: <<open, settled, added>>. *)
Record(open, settled, r, p) ==
    IF r \in Named /\ r \in OpenReqs(open) /\ Bug # "no-dedupe"
    THEN <<[open EXCEPT ![IndexOf(open, r)].price = IF Bug = "keep-first" THEN @ ELSE p], settled, FALSE>>
    ELSE IF r \in Unnamed
    THEN <<open, Bump(settled, r), TRUE>>
    ELSE IF Len(open) = MaxOpen
    THEN <<Append(Tail(open), [req |-> r, price |-> p]), Bump(settled, Head(open).req), TRUE>>
    ELSE <<Append(open, [req |-> r, price |-> p]), settled, TRUE>>

Init ==
    /\ up = TRUE
    /\ crashes = 0
    /\ delivered = None
    /\ newest = [r \in Requests |-> "none"]
    /\ mopen = <<>> /\ msettled = None /\ mtotals = None
    /\ sopen = <<>> /\ ssettled = None /\ stotals = None
    /\ owed = FALSE
    /\ recorded = {}

(* The provider delivers request r's evidence p, and fx records and saves it. *)
Deliver(r, p) ==
    /\ up /\ ~owed
    /\ delivered[r] < (IF r \in Named THEN MaxDeliveries ELSE 1)
    /\ delivered[r] > 0 => (LateDuplicates \/ r \in OpenReqs(mopen))
    \* A provider's evidence only firms up.
    /\ newest[r] = "reported" => p = "reported"
    /\ LET out == Record(mopen, msettled, r, p)
           totals == IF out[3] \/ Bug = "count-replaced" THEN Bump(mtotals, r) ELSE mtotals
       IN /\ mopen' = out[1] /\ msettled' = out[2] /\ mtotals' = totals
          /\ sopen' = out[1] /\ ssettled' = out[2]
          /\ IF Bug = "totals-apart"
             THEN owed' = TRUE /\ UNCHANGED stotals
             ELSE stotals' = totals /\ UNCHANGED owed
    /\ delivered' = Bump(delivered, r)
    /\ newest' = [newest EXCEPT ![r] = p]
    /\ recorded' = recorded \cup {r}
    /\ UNCHANGED <<up, crashes>>

(* Bug "totals-apart": the second write. *)
SaveTotals ==
    /\ up /\ owed
    /\ stotals' = mtotals
    /\ owed' = FALSE
    /\ UNCHANGED <<up, crashes, delivered, newest, mopen, msettled, mtotals, sopen, ssettled, recorded>>

(* A kill at any point between two writes. *)
Crash ==
    /\ up /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ crashes' = crashes + 1
    /\ owed' = FALSE
    /\ UNCHANGED <<delivered, newest, mopen, msettled, mtotals, sopen, ssettled, stotals, recorded>>

(* A resume reads the newest saved line. Bug "replay-on-resume" also *)
(* records each saved open request again.                            *)
Replayed(f) == [r \in Requests |-> f[r] + (IF Bug = "replay-on-resume" /\ r \in OpenReqs(sopen) THEN 1 ELSE 0)]

Resume ==
    /\ ~up
    /\ up' = TRUE
    /\ mopen' = sopen
    /\ msettled' = Replayed(ssettled)
    /\ mtotals' = Replayed(stotals)
    /\ UNCHANGED <<crashes, delivered, newest, sopen, ssettled, stotals, owed, recorded>>

Next ==
    \/ \E r \in Requests, p \in Prices : Deliver(r, p)
    \/ SaveTotals
    \/ Crash
    \/ Resume

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ up \in BOOLEAN /\ owed \in BOOLEAN
    /\ crashes \in 0..MaxCrashes
    /\ delivered \in [Requests -> Nat]
    /\ newest \in [Requests -> Prices \cup {"none"}]
    /\ mopen \in Seq(Entry) /\ sopen \in Seq(Entry)
    /\ Len(sopen) <= MaxOpen
    /\ msettled \in [Requests -> Nat] /\ ssettled \in [Requests -> Nat]
    /\ mtotals \in [Requests -> Nat] /\ stotals \in [Requests -> Nat]
    /\ recorded \subseteq Requests

(* Every request a write recorded is counted exactly once in the saved *)
(* line and in the running ledger, through every stop and resume; no   *)
(* other request is counted.                                           *)
CountedOnce ==
    \A r \in Requests :
        /\ Counted(sopen, ssettled, r) = IF r \in recorded THEN 1 ELSE 0
        /\ up => Counted(mopen, msettled, r) = IF r \in recorded THEN 1 ELSE 0

(* The saved D92 totals count each request as often as its providers *)
(* record does, so a repeated request adds to neither.               *)
TotalsMatch ==
    \A r \in Requests : stotals[r] = Counted(sopen, ssettled, r)

(* An open request keeps the newest evidence its provider gave, so a *)
(* confirmation replaces a pending price.                            *)
NewestEvidence ==
    \A i \in 1..Len(sopen) : sopen[i].price = newest[sopen[i].req]

(* Witness: a confirmation replaced a pending price that a stop and a *)
(* resume kept. The design must reach it, so NewestEvidence and       *)
(* CountedOnce are not vacuous.                                       *)
NoConfirmAfterResume ==
    ~(crashes > 0 /\ \E i \in 1..Len(sopen) : sopen[i].price = "reported" /\ delivered[sopen[i].req] > 1)

(* Witness: a request settled while others stayed open. *)
NoSettledNamed ==
    \A r \in Named : ssettled[r] = 0
=============================================================================
