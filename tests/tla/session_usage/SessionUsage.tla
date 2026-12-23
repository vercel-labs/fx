---------------------------- MODULE SessionUsage ----------------------------
(***************************************************************************)
(* Who billed each request of one session                                  *)
(* (src/core/session_usage/session_usage.zig, src/core/session/            *)
(* session_adapter.zig recordUsage, D121 in                                *)
(* tests/tla/session_manager/system-design.md).                            *)
(*                                                                         *)
(* A provider answers requests, some of them named by an id. A named       *)
(* request's evidence can come again, such as a repeated confirmation, a   *)
(* confirmed price after a pending one, or newer token counts, or a        *)
(* delivery with no counts. fx records each delivery into its ledger and   *)
(* writes the ledger with the D92 totals as one `set usage`                *)
(* line, so a process kill (SIGKILL) at any point keeps what was written.  *)
(* In-turn `set usage` skips its own fsync and rides the next durability   *)
(* point (before a model request, before a tool step, on `compacted`, on   *)
(* turn end, on `markClosing`, on between-turn `set usage`, or on `close`, *)
(* D126); a sudden power loss or OS crash mid-turn can drop unsynced       *)
(* in-turn lines, whereas `Crash` below models SIGKILL. A resume reads the *)
(* newest line back. The ledger keeps at most MaxOpen (16, fixed for       *)
(* release compatibility) named requests open; the oldest then settles,    *)
(* and its id is forgotten. Future side-call callers must avoid pushing    *)
(* open main-request ids past MaxOpen.                                     *)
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
    Counts,         \* the token counts a delivery may report, "none" among them
    LateDuplicates, \* evidence may come again after its request settled
    Bug

ASSUME Named \cap Unnamed = {}
ASSUME MaxOpen \in Nat \ {0} /\ MaxDeliveries \in Nat \ {0} /\ MaxCrashes \in Nat
ASSUME Counts \subseteq {"none", "one", "two"} /\ "none" \in Counts
ASSUME LateDuplicates \in BOOLEAN
ASSUME Bug \in {"none", "replay-on-resume", "no-dedupe", "count-replaced", "totals-apart", "keep-first",
                "totals-keep-first", "forget-count"}

Requests == Named \cup Unnamed
Prices == {"pending", "reported"}
Entry == [req : Requests, price : Prices, count : Counts]

(* The tokens one delivery reports: one or two, or "none" when it *)
(* reports no count.                                              *)
Tokens(c) == CASE c = "one" -> 1 [] c = "two" -> 2 [] OTHER -> 0
(* Usage.updatedBy: a count the delivery reports replaces the known one, *)
(* and one it leaves out keeps it. Bug "forget-count" takes it as given. *)
Updated(known, c) == IF c = "none" /\ Bug # "forget-count" THEN known ELSE c

VARIABLES
    up,         \* fx is running
    crashes,
    delivered,  \* [Requests -> Nat]: deliveries the provider made
    newest,     \* [Requests -> Prices \cup {"none"}]: its newest price
    known,      \* [Requests -> Counts]: the newest count it reported
    mopen,      \* the running ledger's open requests, oldest first
    msettled,   \* [Requests -> Nat]: how often its settled sums count each
    mstokens,   \* [Requests -> Nat]: the tokens its settled sums hold of each
    mtotals,    \* [Requests -> Nat]: the tokens its D92 totals hold of each
    sopen,      \* the same four, as the newest saved line holds them
    ssettled,
    sstokens,
    stotals,
    owed,       \* Bug "totals-apart": the totals wait for a second write
    recorded    \* requests a write recorded

vars == <<up, crashes, delivered, newest, known, mopen, msettled, mstokens, mtotals, sopen, ssettled, sstokens, stotals, owed, recorded>>

None == [r \in Requests |-> 0]

OpenReqs(open) == {open[i].req : i \in 1..Len(open)}
IndexOf(open, r) == CHOOSE i \in 1..Len(open) : open[i].req = r
Counted(open, settled, r) == settled[r] + Cardinality({i \in 1..Len(open) : open[i].req = r})
Bump(f, r) == [f EXCEPT ![r] = @ + 1]
AddTo(f, r, n) == [f EXCEPT ![r] = @ + n]

RECURSIVE OpenTokens(_, _)
OpenTokens(open, r) ==
    IF open = <<>> THEN 0
    ELSE (IF Head(open).req = r THEN Tokens(Head(open).count) ELSE 0) + OpenTokens(Tail(open), r)

(* The tokens a ledger holds of request r: its settled sums and its open entries. *)
LedgerTokens(open, stokens, r) == stokens[r] + OpenTokens(open, r)

(* Ledger.record: <<open, settled, settled tokens, replaced, before,   *)
(* after>>, where before and after are the request's tokens the ledger  *)
(* held before and holds now, and the D92 totals move by the same       *)
(* change. A new request held none before.                              *)
Record(open, settled, stokens, r, p, c) ==
    IF r \in Named /\ r \in OpenReqs(open) /\ Bug # "no-dedupe"
    THEN LET i == IndexOf(open, r)
             count == Updated(open[i].count, c)
         IN <<[open EXCEPT ![i].price = IF Bug = "keep-first" THEN @ ELSE p, ![i].count = count],
              settled, stokens, TRUE, Tokens(open[i].count), Tokens(count)>>
    ELSE IF r \in Unnamed
    THEN <<open, Bump(settled, r), AddTo(stokens, r, Tokens(c)), FALSE, 0, Tokens(c)>>
    ELSE IF Len(open) = MaxOpen
    THEN <<Append(Tail(open), [req |-> r, price |-> p, count |-> c]), Bump(settled, Head(open).req),
           AddTo(stokens, Head(open).req, Tokens(Head(open).count)), FALSE, 0, Tokens(c)>>
    ELSE <<Append(open, [req |-> r, price |-> p, count |-> c]), settled, stokens, FALSE, 0, Tokens(c)>>

(* recordReply: the totals after the delivery of c. Bug "count-replaced"  *)
(* adds every delivery's tokens; Bug "totals-keep-first" leaves a repeated *)
(* request's totals as they were.                                          *)
Totals(totals, r, c, out) ==
    CASE Bug = "count-replaced" -> AddTo(totals, r, Tokens(c))
      [] Bug = "totals-keep-first" /\ out[4] -> totals
      [] OTHER -> [totals EXCEPT ![r] = @ - out[5] + out[6]]

Init ==
    /\ up = TRUE
    /\ crashes = 0
    /\ delivered = None
    /\ newest = [r \in Requests |-> "none"]
    /\ known = [r \in Requests |-> "none"]
    /\ mopen = <<>> /\ msettled = None /\ mstokens = None /\ mtotals = None
    /\ sopen = <<>> /\ ssettled = None /\ sstokens = None /\ stotals = None
    /\ owed = FALSE
    /\ recorded = {}

(* The provider delivers request r's price p and token count c, and fx *)
(* records and saves them.                                               *)
Deliver(r, p, c) ==
    /\ up /\ ~owed
    /\ delivered[r] < (IF r \in Named THEN MaxDeliveries ELSE 1)
    /\ delivered[r] > 0 => (LateDuplicates \/ r \in OpenReqs(mopen))
    \* A provider's price only firms up; its counts may change.
    /\ newest[r] = "reported" => p = "reported"
    /\ LET out == Record(mopen, msettled, mstokens, r, p, c)
           totals == Totals(mtotals, r, c, out)
       IN /\ mopen' = out[1] /\ msettled' = out[2] /\ mstokens' = out[3] /\ mtotals' = totals
          /\ sopen' = out[1] /\ ssettled' = out[2] /\ sstokens' = out[3]
          /\ IF Bug = "totals-apart"
             THEN owed' = TRUE /\ UNCHANGED stotals
             ELSE stotals' = totals /\ UNCHANGED owed
    /\ delivered' = Bump(delivered, r)
    /\ newest' = [newest EXCEPT ![r] = p]
    /\ known' = [known EXCEPT ![r] = IF c = "none" THEN @ ELSE c]
    /\ recorded' = recorded \cup {r}
    /\ UNCHANGED <<up, crashes>>

(* Bug "totals-apart": the second write. *)
SaveTotals ==
    /\ up /\ owed
    /\ stotals' = mtotals
    /\ owed' = FALSE
    /\ UNCHANGED <<up, crashes, delivered, newest, known, mopen, msettled, mstokens, mtotals, sopen, ssettled, sstokens, recorded>>

(* A process kill (SIGKILL) at any point between two writes; written bytes *)
(* stay in the kernel page cache. Power loss of unsynced in-turn lines is  *)
(* not modeled here (D126).                                                *)
Crash ==
    /\ up /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ crashes' = crashes + 1
    /\ owed' = FALSE
    /\ UNCHANGED <<delivered, newest, known, mopen, msettled, mstokens, mtotals, sopen, ssettled, sstokens, stotals, recorded>>

(* A resume reads the newest saved line. Bug "replay-on-resume" also *)
(* records each saved open request again, into its settled sums.     *)
Replaying(r) == Bug = "replay-on-resume" /\ r \in OpenReqs(sopen)
Replayed(f) == [r \in Requests |-> f[r] + (IF Replaying(r) THEN 1 ELSE 0)]
ReplayedTokens(f) == [r \in Requests |-> f[r] + (IF Replaying(r) THEN OpenTokens(sopen, r) ELSE 0)]

Resume ==
    /\ ~up
    /\ up' = TRUE
    /\ mopen' = sopen
    /\ msettled' = Replayed(ssettled)
    /\ mstokens' = ReplayedTokens(sstokens)
    /\ mtotals' = ReplayedTokens(stotals)
    /\ UNCHANGED <<crashes, delivered, newest, known, sopen, ssettled, sstokens, stotals, owed, recorded>>

Next ==
    \/ \E r \in Requests, p \in Prices, c \in Counts : Deliver(r, p, c)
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
    /\ known \in [Requests -> Counts]
    /\ mopen \in Seq(Entry) /\ sopen \in Seq(Entry)
    /\ Len(sopen) <= MaxOpen
    /\ msettled \in [Requests -> Nat] /\ ssettled \in [Requests -> Nat]
    /\ mstokens \in [Requests -> Nat] /\ sstokens \in [Requests -> Nat]
    /\ mtotals \in [Requests -> Nat] /\ stotals \in [Requests -> Nat]
    /\ recorded \subseteq Requests

(* Every request a write recorded is counted exactly once in the saved *)
(* line and in the running ledger, through every stop and resume; no   *)
(* other request is counted.                                           *)
CountedOnce ==
    \A r \in Requests :
        /\ Counted(sopen, ssettled, r) = IF r \in recorded THEN 1 ELSE 0
        /\ up => Counted(mopen, msettled, r) = IF r \in recorded THEN 1 ELSE 0

(* The saved D92 totals hold each request's tokens as its providers    *)
(* record does, so a repeated request adds to neither, and newer counts *)
(* change both alike.                                                   *)
TotalsMatch ==
    \A r \in Requests : stotals[r] = LedgerTokens(sopen, sstokens, r)

(* An open request keeps the newest evidence its provider gave, so a *)
(* confirmation replaces a pending price and newer counts replace    *)
(* older ones, and a delivery with no count keeps the known one.     *)
NewestEvidence ==
    \A i \in 1..Len(sopen) :
        /\ sopen[i].price = newest[sopen[i].req]
        /\ sopen[i].count = known[sopen[i].req]

(* Witness: a confirmation replaced a pending price that a stop and a *)
(* resume kept. The design must reach it, so NewestEvidence and       *)
(* CountedOnce are not vacuous.                                       *)
NoConfirmAfterResume ==
    ~(crashes > 0 /\ \E i \in 1..Len(sopen) : sopen[i].price = "reported" /\ delivered[sopen[i].req] > 1)

(* Witness: a request settled while others stayed open. *)
NoSettledNamed ==
    \A r \in Named : ssettled[r] = 0
=============================================================================
